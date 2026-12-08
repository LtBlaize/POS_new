# FluxPoint Product Images Roadmap

**Created:** December 8, 2026
**Repo:** `C:\Code\POS_new` (GitHub: LtBlaize/POS_new)
**Goal:** Every product can have an image. The image shows on the POS even offline, uses little database space, and keeps cloud bandwidth low.

---

## 1. Where things stand (read from your code on Dec 8)

### Already built (do not rebuild)

| Piece | Where | What it does |
|---|---|---|
| Product fields | `lib/core/models/product.dart` | `imageUrl` (cloud) and `localImagePath` (this device only). `localImagePath` is not sent to Supabase, which is correct. |
| Local DB column | `local_db_service.dart` (v17) | `products.local_image_path` |
| Upsert safety | `local_db_service.dart:1197` | `COALESCE(excluded.local_image_path, products.local_image_path)` keeps the cached photo when a product syncs down from Supabase. |
| Compress + save | `image_storage_service.dart` (`ProductImagePipeline`) | Resizes to 800 px longest side, JPEG quality 75, saves to `app docs/product_images/{productId}.jpg` |
| Storage backend | `image_storage_service.dart` (`SupabaseImageStorage`) | Bucket `product-images`, path `{business_id}/{productId}.jpg`, `upsert: true`, returns a public URL. Has an abstract interface, so a later move to Cloudflare R2 only needs a new implementation. |
| Upload queue | `sync_queue_service.dart:462` (`upload_product_image`) | Uploads the local file, writes `image_url` to Supabase, then updates the local row. Works offline because it is queued. |
| Picker UI | `add_product_dialog.dart` | `image_picker` camera/gallery, preview with `Image.file` / `Image.network` |
| Image column on promos | `promo.dart` | `imageUrl` exists |

### Gaps (this roadmap)

1. **The POS screens appear not to show product images.** The grep for `image|Image` in `product_card.dart` returned nothing. Images only show in the add/edit dialog. To verify: other widgets (product grid, cart panel, promo tiles) may render images. See Phase 0.
2. **No shared display widget.** The dialog uses `Image.file` and `Image.network` directly. Nothing downloads `imageUrl` to disk for devices that did not pick the photo.
3. **Other devices have `image_url` but no local file.** A second terminal or the kitchen device would re-download on every view, or show nothing offline.
4. **Stale image risk.** The local file is always `{productId}.jpg` and the remote path is always `{business_id}/{productId}.jpg`. When a photo is replaced, Flutter's image cache and any CDN or HTTP cache can keep showing the old picture because the path does not change.
5. **The bucket is not in a migration.** It was probably created in the Supabase dashboard. A new project or a rebuild would not have it or its access policies.
6. **Cleanup is unclear.** `delete()` exists on the storage service, but it is not confirmed that deleting a product or replacing a photo removes the old file.
7. **No plan limits** on how many images a business can store.

---

## 2. Design decisions

- **Images never go in the database.** Only `image_url` (text) and `local_image_path` (text) are stored.
- **The local file is the source of truth for display.** The cloud URL is only used to fetch the file once per device.
- **Display order:** local file if it exists, then download from `imageUrl` once and cache it, then placeholder icon.
- **One widget everywhere:** `ProductImage`. No screen calls `Image.network` for product photos.
- **Keep the 800 px / q75 pipeline.** Use `cacheWidth` when displaying small tiles so memory stays low. Add a 300 px thumbnail later only if egress or memory becomes a problem.
- **Same pipeline for promos** (`promo.imageUrl`).
- **Receipt logo is separate.** It is one black-and-white bitmap per business, not a product photo.

---

## 3. Phases

Each phase is one small change. New files first, then edits with a backup and `flutter analyze`, committed on its own so it can be reverted.

### Phase 0: Verify (read-only)
- [ ] Find every place product images are (or are not) rendered: product grid, product card, cart rows, promo tiles, orders screen.
- [ ] Read `add_product_dialog.dart` 205-260 (what happens after `_processPickedImage`).
- [ ] Read `local_db_service.dart` 1360-1400 (the method that writes `local_image_path`).
- [ ] Read `product_provider.dart` ~70-100 and `inventory_service.dart` ~215-235.
- [ ] Check whether the `product-images` bucket exists in the Supabase dashboard, whether it is public, and its policies.

### Phase 1: `ProductImage` widget and cache helper (new files only)
- [ ] `lib/core/services/product_image_cache.dart`: `ensureLocalFile(productId, imageUrl)` downloads once to `product_images/`, returns the path, writes `local_image_path`.
- [ ] `lib/shared/widgets/product_image.dart`: takes `localImagePath`, `imageUrl`, `productId`, `size`. Tries local file, then cached download, then placeholder. Uses `cacheWidth`.
- [ ] Unit or widget test with a temp directory and a fake downloader.

### Phase 2: Use it on the POS screens
- [ ] Product card in the POS grid.
- [ ] Cart rows (`cart_provider.dart` already passes `imageUrl`).
- [ ] Promo tiles (`promo_grid.dart`).
- [ ] Make the grid look right with no image (placeholder or text-only layout).
- [ ] Add/edit dialog preview switches to the same widget.

### Phase 3: Other devices
- [ ] When a product arrives from Supabase with `image_url` and no local file, download in the background (not blocking the grid).
- [ ] Retry quietly when the device comes back online.
- [ ] Do not download on mobile data without a setting, if kitchen or phone devices ever use cellular.

### Phase 4: Staleness fixes
- [ ] Use a versioned remote path, for example `{business_id}/{productId}_{timestamp}.jpg`, or append `?v=` to the URL.
- [ ] Use a versioned local filename (or evict `FileImage` from `imageCache`) when the photo changes.
- [ ] Delete the previous remote file after a successful replacement upload.
- [ ] Delete the remote and local files when a product is deleted.

### Phase 5: Supabase side
- [ ] Migration that creates the `product-images` bucket (public read, 1 MB file size limit, image MIME types only).
- [ ] Storage policies: only members of a business can write under `{business_id}/`.
- [ ] Keep a rollback file, as with the CRM migrations.
- [ ] Add a periodic check of total storage used.

### Phase 6: Plan gating and limits
- [ ] Decide the split. Suggestion: Starter has no product photos (or a very small cap); Growth has photos with a per-business image cap; Pro has a higher cap and promo images.
- [ ] Add a `productImages` flag in `feature_manager.dart` (check how plans are gated first).
- [ ] Show an upgrade prompt in the picker when over the cap.
- [ ] Count images per business in the app and enforce the cap before upload.

### Phase 7: Receipt logo (separate feature)
- [ ] One logo per business, converted to 1-bit black and white at the right width (about 384 dots for 58 mm, 576 for 80 mm; some printers use 512).
- [ ] Cache the converted bitmap so Bluetooth printing is not slow.
- [ ] Find out how receipts are printed (raw ESC/POS bytes or PDF through the Windows driver) before choosing the method.
- [ ] Gate on Growth and above with the receipt customization settings.

---

## 4. Testing checklist (per phase)

- [ ] Take a photo, save the product, image shows immediately on the grid.
- [ ] Turn off the internet. Image still shows after restarting the app.
- [ ] Turn the internet on. The upload completes and `image_url` is set in Supabase.
- [ ] Sign in on a second device. Images appear and are downloaded only once (check network use).
- [ ] Replace the photo. The new image shows on both devices (no stale picture).
- [ ] Delete the product. Remote and local files are removed.
- [ ] A product with no image shows the placeholder and the grid is not broken.
- [ ] A product whose local file was deleted by hand falls back to the URL.
- [ ] Release build (not Debug) on the real POS hardware: grid scroll stays smooth with 100+ products.

---

## 5. Cost notes (Supabase, as read from the pricing page on Dec 8, 2026)

- Free plan: 1 GB file storage, 5 GB egress per month, projects pause after a week of inactivity.
- Pro plan ($25/month): 100 GB file storage included, 250 GB egress included, then about $0.021 per GB for storage and $0.09 per GB for egress.
- At about 50 KB per image, 1 GB holds roughly 20,000 images.
- The cost that grows fastest is egress, which is why local caching (Phases 1 and 3) matters more than the storage itself.
- Cloudflare R2 (free storage allowance and no egress fees, from memory, check current limits) is the fallback if egress becomes a problem. The `ImageStorageService` interface is already in place for that move.

---

## 6. Open questions

1. Is the `product-images` bucket public, and what policies does it have today?
2. Are product images shown anywhere on the POS grid already, in a widget not yet seen?
3. Which plan should get product photos, and what should the per-plan cap be?
4. Do kitchen devices or phones need product images, or only POS terminals?
5. How are receipts printed (raw ESC/POS or PDF)? This decides the logo approach.

---

## 7. Related work still open

- Kitchen status revert fix: committed as `5e4b6d8` on `main` and pushed. Waiting for the client to confirm that one-round orders now stay on "Preparing", and whether a card goes back to Pending only on orders with more than one round (the `deriveOrderStatus` rule).
- Receipt customization screen (settings per business, live preview, locked required fields). The plan gating for this has not been checked yet.
- NexusAI executor wiring (separate project).
