# Monke Icon Maker

Build your own Gorilla Tag-style YouTube icon in the browser.

The whole app is a single self-contained `index.html` (images and font embedded), so it can be hosted with GitHub Pages as-is.

## 🧪 Early access: how updates are released

Every update goes to the owner for review first:

1. Make changes in **`early-access.html`** only (it's the same app as `index.html`). It's served at
   `https://orangemonke.co.uk/early-access.html`, where only the owner account can use it (everyone else sees a lock
   screen) and search engines are told not to list it.
2. The owner tries it and approves it (or asks for changes, which also go in `early-access.html`).
3. Once approved, copy it over the live site: `cp early-access.html index.html`, set the new update note's
   `data-time` to the moment it goes live, then commit and push.

`index.html` should never get changes that haven't been through early access.
