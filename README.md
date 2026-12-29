# VoltDex Supabase

PostgreSQL, Auth and private image storage for [VoltDex on Android](https://github.com/choudharyjayesh668/voltdex).

A shop owner imports a supplier’s Excel price list on one phone. The app shows which variants changed and which products are missing. When the owner confirms, PostgreSQL publishes one catalogue version. Other phones fetch the changes and search their local Room database, even if the connection drops during a signed-in session.

## How a price reaches another phone

```mermaid
flowchart TD
    A["Owner selects an Excel workbook"] --> B["Android parses rows and sends batches"]
    B --> C["PostgreSQL checks rows and prepares a preview"]
    C --> D{"Valid and confirmed?"}
    D -->|No| E["Keep the published catalogue unchanged"]
    D -->|Yes| F["Commit changes and import history together"]
    F --> G["Other phones sync changes by version"]
    G --> H["Room updates the offline search index"]
```

A company and its case-insensitive `variant_key` identify each variant. For example, a white switch and a black switch can share a product code. Updating the white switch from ₹100.00 to ₹115.50 keeps its UUID and image assignment. Prices use `numeric(12,2)` in INR. An unchanged import records `NO_CHANGES` and leaves the catalogue version alone.

## Run locally

Use Docker, Node.js 20 or later and npm. Use PowerShell 7 for the HTTP integration tests. The lockfile pins Supabase CLI 2.122.1. Stop other local Supabase stacks using the same ports before starting.

```sh
git clone https://github.com/choudharyjayesh668/voltdex-supabase.git
cd voltdex-supabase
npm ci
npx supabase start
npx supabase db lint --local
npx supabase test db --local
```

The first start applies [six migrations](supabase/migrations/) and loads [eight synthetic variants across three companies](supabase/seed.sql). The seed creates no owner. Open [local Studio](http://127.0.0.1:54323) to inspect the tables. The API listens on port 54321 and PostgreSQL on 54322. Stop the stack with `npx supabase stop`.

### Test as the owner and a regular user

1. Use a disposable local project. In Studio, create a test account under **Authentication → Users** and copy its user ID.
2. In the local SQL editor, run the initial insert from the [owner setup template](supabase/operator/bind_owner.sql) using that ID. Leave the committed template unchanged. An existing binding should be reviewed before making any change.
3. Configure the [Android client](https://github.com/choudharyjayesh668/voltdex) using its ignored local properties. For the standard Android emulator, use `http://10.0.2.2:54321` and the local publishable key in the debug configuration. Never put a privileged server key in the app.
4. Sign in as the owner, select a test company, import the workbook and confirm the preview. Sign in separately as a regular tester to check the published price. The tester should have no Admin tab or write access.

The [local configuration](supabase/config.toml) permits test signups without email confirmation. For a hosted installation, use a separate project. Keep signup closed until you have created and verified your owner account. Enable email verification and configure recovery before handling real customer data. Catalogue reads are available to signed-in users, so review who can register.

## Database access

| Caller | Access |
| --- | --- |
| Signed out | No catalogue or product image access |
| Signed-in tester | Published products, active companies, version changes and images attached to active products |
| Bound owner | Company management, import previews, publishing, retirement, history and image management |

The [policies and grants](supabase/migrations/20261229000002_voltdex_rls_and_grants.sql) check the session’s user ID against a single binding in `private.app_owner`. The client cannot assign an owner. The private schema also contains staged rows, validation errors and audit records. The [Storage policies](supabase/migrations/20261229000005_voltdex_storage_policies.sql) restrict the private `product-images` bucket to WebP objects up to 5 MiB each.

## API guide

| Operation | PostgreSQL functions |
| --- | --- |
| Check access and catalogue version | `is_current_user_owner`, `get_catalogue_version` |
| Load a snapshot | `list_active_companies`, `get_products_count`, `get_products_page` |
| Sync later changes | `get_product_changes_count`, `get_product_changes_cursor` |
| Start and stage an import | `admin_start_import_preview`, `admin_stage_import_batch` |
| Inspect differences and errors | `admin_finalize_import_preview`, `admin_get_import_preview_diffs`, `admin_get_import_preview_errors` |
| Publish or cancel | `admin_publish_import_preview`, `admin_cancel_import_preview` |
| Retire products explicitly | `admin_retire_products` |
| Manage images | `admin_publish_single_image`, `admin_publish_bulk_images`, `admin_assign_shared_image`, `admin_remove_product_image` |

Android reads the workbook. Required headers on row 1 of the **Catalogue** sheet are `variant_key`, `product_code`, `product_name`, `category`, `price_inr`, `price_type`, `unit` and `pack_quantity`. The database validates staged batches and rejects incomplete or stale previews. Previews expire after 30 minutes. Missing products stay active until the owner retires them.

## Verification

The [GitHub Actions workflow](.github/workflows/supabase-ci.yml) starts a disposable local stack. It runs database lint, [42 access and workflow assertions plus 5 scale and edge-case checks](supabase/tests/database/), then creates synthetic users and runs the [HTTP suite](scripts/test-supabase-integration.ps1). It repeats the SQL tests after the owner exists to check test isolation.

The HTTP suite uses the same valid WebP for the owner and tester upload paths. It verifies the owner can read the uploaded bytes, checks anonymous and tester restrictions, and removes the test object. Supply local test credentials through the shell for the owner checks. The workflow demonstrates the setup without requiring a hosted project.

## Optional components

- [FCM dispatcher](supabase/functions/dispatch-fcm/index.ts) sends a catalogue version hint. It is disabled by default. Normal client sync works without Firebase. Review the [environment template](supabase/.env.example) for optional settings.
- [Legacy transfer tool](tools/migrate-legacy-to-supabase.ps1) is for an existing PostgreSQL catalogue. Skip it on a fresh install. Rehearse with `-DryRun` and test a backup restore before a real transfer. Keep connection strings, exports and service credentials outside Git.
