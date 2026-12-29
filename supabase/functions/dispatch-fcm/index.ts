// Optional Supabase Edge Function: dispatch-fcm
//
// Strictly OPTIONAL and disabled by default (FCM_ENABLED must equal "true").
// Validates the caller's JWT and verifies owner permission via `is_current_user_owner`
// before reading pending outbox rows or sending silent data-only FCM messages.
//
// Message contract (matches Android CatalogueUpdateMessageParser strictly):
//   { "type": "catalogue_updated", "catalogueVersion": "<ver>", "schemaVersion": "1" }
//
// No customer data, no notification block, no hardcoded credentials.

import { createClient } from "https://esm.sh/@supabase/supabase-js@2.49.4";

interface OutboxRow {
  catalogue_version: number;
  environment: string;
  topic: string;
  attempt_count: number;
}

Deno.serve(async (req: Request): Promise<Response> => {
  if (req.method !== "POST") {
    return jsonResponse({ error: "Method not allowed" }, 405);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  const fcmEnabled = Deno.env.get("VOLTDEX_FCM_ENABLED") === "true";

  if (!supabaseUrl || !anonKey || !serviceRoleKey) {
    return jsonResponse({ error: "Server configuration missing" }, 500);
  }

  const authHeader = req.headers.get("Authorization") ?? "";
  if (!authHeader.startsWith("Bearer ")) {
    return jsonResponse({ error: "Authentication required" }, 401);
  }

  // Validate caller JWT & owner status using user-scoped client (never trust request body).
  const userClient = createClient(supabaseUrl, anonKey, {
    global: { headers: { Authorization: authHeader } },
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const { data: userData, error: userErr } = await userClient.auth.getUser();
  if (userErr || !userData.user) {
    return jsonResponse({ error: "Invalid or expired token" }, 401);
  }

  const { data: isOwner, error: ownerErr } = await userClient.rpc("is_current_user_owner");
  if (ownerErr || isOwner !== true) {
    return jsonResponse({ error: "Owner access required" }, 403);
  }

  if (!fcmEnabled) {
    return jsonResponse({ status: "disabled", dispatched: 0 }, 200);
  }

  const projectId = Deno.env.get("VOLTDEX_FCM_PROJECT_ID") ?? "";
  const serviceAccountJson = Deno.env.get("VOLTDEX_FCM_SERVICE_ACCOUNT_JSON") ?? "";
  if (!projectId || !serviceAccountJson) {
    return jsonResponse({ error: "FCM sender secrets are not configured" }, 503);
  }

  const adminClient = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  // Read highest pending outbox entry only.
  const { data: pendingRows, error: queryErr } = await adminClient
    .from("fcm_catalogue_outbox")
    .select("catalogue_version, environment, topic, attempt_count")
    .eq("status", "PENDING")
    .lte("next_retry_at", new Date().toISOString())
    .order("catalogue_version", { ascending: false })
    .limit(1);

  if (queryErr) {
    return jsonResponse({ error: "Failed to query outbox" }, 500);
  }

  if (!pendingRows || pendingRows.length === 0) {
    return jsonResponse({ status: "empty", dispatched: 0 }, 200);
  }

  const latest = pendingRows[0] as OutboxRow;
  // Note: Full OAuth2 JWT exchange for FCM HTTP v1 API should use the configured
  // service account secret when enabled in a hosted project.
  const accessToken = await getGoogleOAuthToken(serviceAccountJson);
  const fcmEndpoint = `https://fcm.googleapis.com/v1/projects/${encodeURIComponent(projectId)}/messages:send`;

  const fcmRes = await fetch(fcmEndpoint, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${accessToken}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({
      message: {
        topic: latest.topic,
        android: { priority: "NORMAL" },
        data: {
          type: "catalogue_updated",
          catalogueVersion: String(latest.catalogue_version),
          schemaVersion: "1",
        },
      },
    }),
  });

  if (!fcmRes.ok) {
    await adminClient
      .from("fcm_catalogue_outbox")
      .update({
        attempt_count: latest.attempt_count + 1,
        next_retry_at: new Date(Date.now() + 60_000).toISOString(),
        last_error_category: `HTTP_${fcmRes.status}`,
      })
      .eq("catalogue_version", latest.catalogue_version);
    return jsonResponse({ status: "retry_scheduled", http_status: fcmRes.status }, 502);
  }

  const nowIso = new Date().toISOString();
  await adminClient
    .from("fcm_catalogue_outbox")
    .update({
      status: "DISPATCHED",
      attempt_count: latest.attempt_count + 1,
      dispatched_at: nowIso,
      last_error_category: null,
    })
    .eq("catalogue_version", latest.catalogue_version);

  await adminClient
    .from("fcm_catalogue_outbox")
    .update({
      status: "COALESCED",
      dispatched_at: nowIso,
      last_error_category: "COALESCED",
    })
    .eq("status", "PENDING")
    .lt("catalogue_version", latest.catalogue_version);

  return jsonResponse({
    status: "dispatched",
    catalogue_version: latest.catalogue_version,
    topic: latest.topic,
  });
});

async function getGoogleOAuthToken(serviceAccountJson: string): Promise<string> {
  const sa = JSON.parse(serviceAccountJson) as { client_email: string; private_key: string; token_uri?: string };
  if (!sa.client_email || !sa.private_key) {
    throw new Error("Invalid FCM service account configuration");
  }
  const nowSec = Math.floor(Date.now() / 1000);
  const header = base64UrlEncode(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const claim = base64UrlEncode(JSON.stringify({
    iss: sa.client_email,
    scope: "https://www.googleapis.com/auth/firebase.messaging",
    aud: sa.token_uri ?? "https://oauth2.googleapis.com/token",
    iat: nowSec,
    exp: nowSec + 3600,
  }));
  const signingInput = `${header}.${claim}`;
  const pemBody = sa.private_key
    .replace(/-----BEGIN PRIVATE KEY-----/, "")
    .replace(/-----END PRIVATE KEY-----/, "")
    .replace(/\s+/g, "");
  const keyBytes = Uint8Array.from(atob(pemBody), (c) => c.charCodeAt(0));
  const cryptoKey = await crypto.subtle.importKey(
    "pkcs8",
    keyBytes,
    { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const sig = await crypto.subtle.sign(
    "RSASSA-PKCS1-v1_5",
    cryptoKey,
    new TextEncoder().encode(signingInput),
  );
  const jwt = `${signingInput}.${base64UrlEncodeBytes(new Uint8Array(sig))}`;

  const tokenRes = await fetch(sa.token_uri ?? "https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
      assertion: jwt,
    }),
  });
  if (!tokenRes.ok) {
    throw new Error(`OAuth token exchange failed (${tokenRes.status})`);
  }
  const tokenJson = (await tokenRes.json()) as { access_token: string };
  return tokenJson.access_token;
}

function base64UrlEncode(text: string): string {
  return base64UrlEncodeBytes(new TextEncoder().encode(text));
}

function base64UrlEncodeBytes(bytes: Uint8Array): string {
  let binary = "";
  for (const b of bytes) binary += String.fromCharCode(b);
  return btoa(binary).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function jsonResponse(body: Record<string, unknown>, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json",
      "Cache-Control": "no-store",
    },
  });
}
