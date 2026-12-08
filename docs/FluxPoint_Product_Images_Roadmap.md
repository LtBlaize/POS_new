# FluxPoint Product Images Roadmap

**Created:** December 8, 2026 | **Last updated:** December 8, 2026 (Phase 0 reads done)
**Repo:** `C:\Code\POS_new` (GitHub: LtBlaize/POS_new)
**Goal:** Every product can have an image. The image shows on the POS even offline, uses little database space, and keeps cloud bandwidth low.

---

## 1. Where things stand (read from your code)

### Already built (do not rebuild)

| Piece | Where | What it does |
|---|---|---|
| Product fields | `lib/core/models/product.dart` | `imageUrl` (cloud) and `localImagePath` (this device only). `localImagePath` is not sent to Supabase, which is correct. |
| Local DB column | `local_db_service.dart` (v17) | `products.local_image_path` |
| Upsert safety | `local_db_service.dart:1197` | `COALESCE(excluded.local_image_path, products.local_image_path)` keeps the cached photo when a product syncs down from Supabase. |
| Local path attach | `product_provider.dart:82` | After every cloud fetch the list is re-read from the local DB, so `localImagePath` is on every `Product` the UI receives. |
| Compress + save | `image_storage_service.dart` (`ProductImagePipeline`) | Resizes to 800 px longest side, JPEG quality 75, saves to `app docs/product_images/{productId}.jpg` |
| Storage backend | `image_storage_service.dart` (`SupabaseImageStorage`) | Bucket `product-images`, path `{business_id}/{productId}.jpg`, `upsert: true`, returns a public URL. Abstract interface, so a later move to Cloudflare R2 only needs a new implementation. |
| Upload queue | `sync_queue_service.dart:462` (`upload_product_image`) | Reads the local file, uploads, writes `image_url` to Supabase, then updates the local row. Works offline because it is queued. Shows as "Product photo upload" in sync issues. |
| Save flow | `add_product_dialog.dart:205` (`_processPickedImage`) | compress and save locally, then `updateProductLocalImage`, then enqueue `upload_product_image` |
| Picker UI | `add_product_dialog.dart` | `image_picker` camera/gallery (maxWidth 2000, quality 90, then the pipeline recompresses), preview with `Image.file` / `Image.network` |
| Image field on promos | `promo.dart`, `promo_provider.dart` | `imageUrl` exists and is passed through |
| Packages | `pubspec.yaml` | `http`, `image`, `path_provider`, `image_picker` are already dependencies. **No new package is needed.** |

### Confirmed gaps (this roadmap)

1. **No POS screen draws product images.** Confirmed by searching all of `lib/` for `Image.file`, `Image.network`, `DecorationImage`, `FileImage`, `NetworkImage`, `CachedNetworkImage` and `FadeInImage`. The only product image drawing is in `add_product_dialog.dart` (lines 974-980). `product_card.dart`, `product_grid.dart`, `promo_grid.dart` and `cart_panel.dart` have no image code. The comment in `product_provider.dart:78-81` says the grid shows the cached photo, but nothing draws it. The data is ready; only the display is missing.
2. **Cart items carry `imageUrl`** (`cart_provider.dart:285`) but nothing displays it. Promo tiles are the same (`cart_provider.dart:249`, `promo_provider.dart`).
3. **Other devices never get the file.** A product that syncs down has `image_url` but no `local_image_path`, and nothing downloads it.
4. **Stale image risk.** The local file is always `{productId}.jpg` and the remote path is always `{business_id}/{productId}.jpg` with `upsert: true`. After a replacement, Flutter's image cache or an HTTP/CDN cache can keep showing the old picture because the path never changes.
5. **Removing a photo is only half done (confirmed).** `add_product_dialog.dart:327` calls `updateProductLocalImage(productId, null)`, which clears the local path only. Confirmed by reading lines 313-328: nothing clears `image_url` or deletes the remote file, so the next sync brings the URL back.
6. **The bucket is not in a migration.** The only `image_url` hits in migrations are the two table columns in the baseline. The bucket was probably made in the dashboard, so a rebuilt project would have no bucket and no access policies.
7. **A missing local file breaks the upload.** The queued upload reads `local_path` from disk. If the file is gone (cleared app data, a different device), the queue entry fails and keeps retrying or dead-letters.
8. **No plan limits** on how many images a business can store.
9. **The add/edit dialog on `main` needs the internet to save, and `feat/qr-refill-requests` changes the same file by about 155 lines (confirmed with `git diff --stat`).** A remove-photo fix on `main` is likely to conflict with it. `_save` writes to Supabase directly, then stores the photo locally. The offline add/edit product commits are on `feat/qr-refill-requests`, not on `main` (as of Dec 8), and probably touch this same file.
10. **Layout facts for Phase 2.** The product card has a 75 px band with the category colour and icon, then the name and price. The grid is 2 to 6 columns at about 130 px each with an aspect ratio of 0.78, so an image tile is roughly 130 x 75 px. The 800 px source images are far bigger than that, so use `cacheWidth` (about 300) to save memory.
11. **Remote photos are never deleted.** `ImageStorageService.delete()` is never called anywhere (confirmed by searching `lib/`; only `upload` is used, at `sync_queue_service.dart:467`). Removing a photo or deleting a product leaves the file in the bucket and, for remove-photo, the `image_url` on the product.
12. **Replacing a photo may not refresh the card (suspected, in `ProductImage`).** The widget only re-checks the file in `initState` and when `localImagePath` or `imageUrl` change. A replaced photo keeps the same local path and the same public URL, so neither changes and the card can keep showing the old picture until it is rebuilt. Fix: also re-check the file modified time in `didUpdateWidget`.
13. **Sync ordering needs no change.** `upload_product_image` and the planned `remove_product_image` both use the product id as record id, so they share the default conflict group `misc:<productId>` and replay in order; a dead entry blocks later ones for the same key.
14. **Products are soft-deleted** (`is_active: false`, with `deactivate_product` / `restore_product` ops), so deleting a product must not delete its photo files; a restored product would lose its picture.
15. **Testing note:** two FluxPoint instances on one PC share the same local database and both want port 8080 (`flutter run` reported the port in use). Close every other FluxPoint window before testing.

---

## 2. Design decisions

- **Images never go in the database.** Only `image_url` and `local_image_path` (text) are stored.
- **The local file is the source of truth for display.** The cloud URL is only used to fetch the file once per device.
- **Display order:** local file if it exists, then download from `imageUrl` once and cache it, then placeholder icon.
- **One widget everywhere:** `ProductImage`. No screen calls `Image.network` for product photos.
- **Download with the existing `http` package** into `image_cache/{hash of URL}.jpg`. The URL decides the file name, so a new URL is a new file (no stale copy) and no database column is needed for downloaded copies. A photo picked on this device still uses `local_image_path`. No `cached_network_image` dependency.
- **Keep the 800 px / q75 pipeline.** Use `cacheWidth` when displaying small tiles so memory stays low. Add a 300 px thumbnail later only if memory or egress becomes a problem.
- **Same widget for promos** (`promo.imageUrl`).
- **Receipt logo is separate.** One black-and-white bitmap per business, not a product photo.

---

## 3. Phases

Each phase is one small change: new files first, then edits with a backup and `flutter analyze`, committed on its own so it can be reverted.

### Phase 0: Verify (read-only) - done except the items marked open
- [x] Find every place product images are drawn. Result: only the add/edit dialog.
- [x] Check image packages. Result: `http`, `image`, `path_provider` present.
- [x] Read the save flow (`_processPickedImage`) and `updateProductLocalImage`.
- [x] Read `add_product_dialog.dart` 260-340. The save writes to Supabase directly, then saves the photo locally and queues the upload. Removing a photo clears only `local_image_path`.
- [x] Read `product_card.dart` and `product_grid.dart`.
- [x] Read `cart_provider.dart` 240-290, `cart_panel.dart` 340-400 and `_PromoCard` in `promo_grid.dart` 129-235. Regular cart items keep the whole `Product`, so `localImagePath` is there. Promo and recipe cart items are rebuilt with `Product.promo(... imageUrl: ...)` and lose `localImagePath`, so they can only use the URL.
- [x] Read `cart_panel.dart` 300-342. A cart row is: quantity stepper, 10 px gap, then the name column. A thumbnail would go between the stepper and the name.
- [x] Read the refill branch version of the dialog. It adds an offline save path (queues `upsert_product`, then `_processPickedImage`), but its online path still has the same remove-photo code (lines 470-480), so it does not fix the bug.
- [x] Found `inventory_service.dart` at `lib/features/inventory/inventory_service.dart`. The comment near line 223 has not been read (low priority).
- [x] `localDbServiceProvider` is in `lib/core/services/local_db_service.dart:53`.
- [ ] Check in the Supabase dashboard: does the `product-images` bucket exist, is it public, what policies does it have?

### Phase 1: `ProductImage` widget and cache helper (new files only)
- [x] `lib/core/services/product_image_cache.dart`: `ProductImageCache.fileForUrl(url)` downloads once with `http` into `image_cache/{hash of url}.jpg` (no DB write), shares one download between callers, and does not retry a failed URL for 60 seconds.
- [x] `lib/shared/widgets/product_image.dart`: takes `localImagePath`, `imageUrl`, `fallback`, `fit`, `cacheWidth`, `borderRadius`. Fills the space it is given. Local file, then cached download, then fallback. Evicts the in-memory copy when the local file changes, which fixes the stale picture after a replacement.
- [x] Tests for the cache helper (temp directory, fake downloader). The widget has no test; the analyzer checks it and Phase 2 uses it.

### Phase 2: Show images on the POS screens (first visible result)
- [x] **Fix remove-photo first.** Removing a photo clears only the local path today, and `image_url` stays in Supabase. Once the grid shows images, the app would download the photo again and it would reappear. Removing must also clear `image_url` (Supabase and the local row).
- [x] Product card (done on branch `feat/product-images`, not merged): the 75 px band at the top (category colour and icon) shows `ProductImage`, with the category icon as the fallback. The tap check mark and the quantity badge stay on top. `ProductCard` already reads the live product, so a new `localImagePath` shows when the list reloads.
- [ ] Product card in the grid (`product_card.dart`).
- [ ] Cart rows (`cart_panel.dart`).
- [ ] Promo tiles (`promo_grid.dart`).
- [ ] (Promo tiles have no way to set an image yet: the promo builder does not read or write `imageUrl`, so the promo tile edit waits for that.) Product cards without an image must still look right (placeholder or text-only layout).
- [ ] Add/edit dialog preview switches to the same widget.

### Phase 3: Other devices
- [ ] A product that arrives with `image_url` and no local file downloads in the background, never blocking the grid.
- [ ] Retry quietly when the device comes back online.
- [ ] Consider a setting to skip downloads on mobile data.

### Phase 4: Staleness and cleanup fixes
- [ ] Before editing `add_product_dialog.dart` (here and for the remove-photo fix), check whether `feat/qr-refill-requests` changes the same file: `git diff main...feat/qr-refill-requests --stat -- lib/features/inventory/widgets/add_product_dialog.dart`.
- [x] Versioned remote path (for example `{business_id}/{productId}_{timestamp}.jpg`) or a `?v=` on the URL.
- [x] Versioned local filename, or evict the old `FileImage` from `imageCache`, when a photo changes.
- [ ] Delete the previous remote file after a successful replacement upload. (Not done: after a replace the old file stays in the bucket. Needs the old URL at upload time.)
- [x] Define what "remove photo" does: clear `image_url`, delete the remote file, delete the local file.
- [x] Decided: do NOT delete photo files when a product is deactivated (it is a soft delete and can be restored). Revisit only if a hard delete is ever added.
- [ ] If the queued upload finds its local file missing, fail with a clear message instead of retrying forever.

### Phase 5: Supabase side
- [ ] Migration that creates the `product-images` bucket (public read, 1 MB file size limit, image MIME types only).
- [ ] Storage policies: only members of a business can write under `{business_id}/`.
- [ ] Rollback file, as with the CRM migrations.
- [ ] Periodic check of total storage used.

### Phase 6: Plan gating and limits
- [ ] Decide the split. Suggestion: Starter has no product photos (or a very small cap), Growth has photos with a per-business cap, Pro has a higher cap and promo images.
- [ ] Add a `productImages` flag in `feature_manager.dart` (check how plans are gated first).
- [ ] Upgrade prompt in the picker when over the cap.
- [ ] Count images per business and enforce the cap before upload.

### Phase 7: Receipt logo (separate feature)
- [ ] One logo per business, converted to 1-bit black and white at the right width (about 384 dots for 58 mm, 576 for 80 mm; some printers use 512).
- [ ] Cache the converted bitmap so Bluetooth printing is not slow.
- [ ] Find out how receipts are printed (raw ESC/POS bytes or PDF through the Windows driver) before choosing the method.
- [ ] Gate on Growth and above with the receipt customization settings.

---

## 4. Testing checklist (per phase)

- [ ] Take a photo, save the product, the image shows on the grid straight away.
- [ ] Turn off the internet. The image still shows after restarting the app.
- [ ] Turn the internet on. The upload completes and `image_url` is set in Supabase.
- [ ] Sign in on a second device. Images appear and are downloaded only once.
- [ ] Replace the photo. The new image shows on both devices (no stale picture).
- [ ] Remove the photo. It disappears everywhere, and the remote file is gone.
- [ ] Delete the product. Remote and local files are removed.
- [ ] A product with no image shows the placeholder and the grid layout is not broken.
- [ ] A product whose local file was deleted by hand falls back to the URL.
- [ ] Release build (not Debug) on the real POS hardware: the grid scrolls smoothly with 100+ products.

---

## 5. Cost notes (Supabase pricing page, read Dec 8, 2026)

- Free plan: 1 GB file storage, 5 GB egress per month, projects pause after a week of inactivity.
- Pro plan ($25/month): 100 GB file storage and 250 GB egress included, then about $0.021 per GB for storage and $0.09 per GB for egress.
- At about 50 KB per image, 1 GB holds roughly 20,000 images.
- Egress grows fastest, which is why local caching (Phases 1 and 3) matters more than storage size.
- Cloudflare R2 (free storage allowance, no egress fees; from memory, check current limits) is the fallback if egress becomes a problem. The `ImageStorageService` interface is already in place for that.

---

## 6. Open questions

1. Is the `product-images` bucket public, and what policies does it have today? (check the dashboard)
2. ~~Are product images shown anywhere on the POS grid already?~~ **Answered: no.**
3. Which plan should get product photos, and what should the per-plan cap be?
4. Do kitchen devices or phones need product images, or only POS terminals?
5. How are receipts printed (raw ESC/POS or PDF)? This decides the logo approach.
6. ~~What does removing a photo do to `image_url` and the remote file today?~~ **Answered: only the local path is cleared. `image_url` and the remote file stay.**
7. Fix remove-photo now or after the refill branch is merged? The refill branch has the same bug and changes the dialog by about 155 lines, so a fix inside the dialog will conflict either way. Options: (a) wait until the refill branch is merged, then fix in the dialog; (b) put the fix lower down (clear `image_url` when `updateProductLocalImage(id, null)` runs, and queue a remote clear in the sync queue) so the dialog is not touched. (c) **Recommended:** change only the one line in the dialog that clears the local path (`updateProductLocalImage(productId, null)`, line 327 on `main`, line 480 on the refill branch; a one-line edit should merge cleanly) and put the logic in a new sync operation `remove_product_image` that clears `image_url` (Supabase and local row), deletes the remote file and deletes the local file. It must be ordered after any queued `upload_product_image` for the same product.

---

## 7. Related work still open

- Kitchen status revert fix: committed as `5e4b6d8` on `main` and pushed. Waiting for the client to confirm that one-round orders now stay on "Preparing", and whether a card goes back to Pending only on orders with more than one round (the `deriveOrderStatus` rule).
- Receipt customization screen (settings per business, live preview, locked required fields). Plan gating for it has not been checked yet.
- Inventory: pressing the + stock button reloads the whole page. Cause not found yet. Clue from the debug log: after each realtime inventory change the product realtime channel closes and subscribes again, which suggests the product provider is rebuilt each time.
- NexusAI executor wiring (separate project).

---

## 8. Change log

- **Dec 8, 2026:** Roadmap created (commit `24cc2fa` on `main`, not pushed yet).
- **Dec 8, 2026:** Phase 0 findings. Confirmed no POS screen draws product images. Confirmed `http`, `image` and `path_provider` are already dependencies, so no new package is needed. Added gaps 5 and 7 (remove-photo behaviour, missing local file at upload time). Marked the "images on the grid?" question as answered. Added the remaining Phase 0 reads.
- **Dec 8, 2026:** Phase 0 reads of the dialog, product card, grid and provider. Confirmed removing a photo clears only the local path, so it must be fixed together with Phase 2 or removed photos would reappear. Confirmed the dialog on `main` is online-only and the offline product commits live on `feat/qr-refill-requests`. Changed the download design: cached copies are named by a hash of the URL, with no DB column.
- **Dec 8, 2026:** Phase 1 added: `ProductImageCache` and `ProductImage` (new files, not used by any screen yet). The first version of the cache hung forever: `whenComplete(() => _inflight.remove(key))` returned the future it was building, so it waited on itself. The cache tests caught it (7 of 8 timed out); fixed with a block body. Promo tile layout: a 48 px header band with an icon and a PROMO badge. The refill branch changes `add_product_dialog.dart` by about 155 lines.
- **Dec 8, 2026:** Phase 2 step 1: the product card shows the photo over the category icon (branch `feat/product-images`). Products without a photo look as before. Findings: the refill branch has the same remove-photo bug; cart rows and promo tiles are not done yet.
- **Dec 8, 2026:** Product card edit committed on `feat/product-images` (`1e5bd4f`), analyzer clean, not merged to `main` yet, so a build from `main` shows no photos. Found that `ImageStorageService.delete()` is never used. Planned the remove-photo fix as a one-line dialog edit plus a new `remove_product_image` sync operation.
- **Dec 8, 2026:** First on-screen test: the photo did not disappear after an update (remove vs replace not confirmed yet). Found the replace-photo refresh weakness in `ProductImage`, the shared ordering group for upload and remove, and that products are soft-deleted.
- **Dec 8, 2026:** On-screen test: remove did not remove and replace did not change. Causes: remove cleared only the local path so `image_url` brought the photo back; replace reused the same file path and URL, and Flutter kept the old decoded image (my eviction did not work with `cacheWidth`). Fix: versioned local and cloud file names, `removeProductImage` helper plus `remove_product_image` sync op, upload skips a missing file. Not done: deleting the previous cloud file on replace.
