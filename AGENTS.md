# Pinduoduo customer-service app

After applying an app code change, rebuild with `05-完整源码/scripts/build_app.sh` to advance the app version and build number. Package the rebuilt app as a DMG for the user to install manually. Place a double-clickable macOS Installer `.pkg` inside the DMG. The package includes Pinduoduo Merchant, the video capture launcher, and the original `.env`. Verify the mounted DMG before handing it over. Preserve the user's automatic-reply run setting and leave installation and launch to the user unless they explicitly request deployment.
