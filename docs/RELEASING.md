# Releasing Viewfinder

Releases are built, signed with Brunch Development's Developer ID, notarized and published by
`.github/workflows/release.yml` when a tag like `v1.0.0` is pushed. The workflow needs five repository
secrets, set once.

| Secret | What it is |
| --- | --- |
| `DEVELOPER_ID_P12_BASE64` | The Developer ID Application certificate and its private key, as a base64 `.p12` |
| `DEVELOPER_ID_P12_PASSWORD` | The password chosen when exporting that `.p12` |
| `ASC_API_KEY_P8_BASE64` | An App Store Connect API key (`AuthKey_XXXXXXXXXX.p8`), base64 |
| `ASC_API_KEY_ID` | That key's Key ID |
| `ASC_API_ISSUER_ID` | The team's Issuer ID |

## 1. Export the Developer ID certificate

The certificate **Developer ID Application: Brunch Development IS (Z9DAB942FD)** is in the login keychain
on Andreas's Mac.

1. Open **Keychain Access** (Spotlight: "Keychain Access").
2. In the sidebar, pick **login** under **Default Keychains**, then the **My Certificates** tab at the top.
3. Find **Developer ID Application: Brunch Development IS (Z9DAB942FD)**. Click the disclosure triangle:
   a private key should appear under it. If there is no key, this Mac can't export it; use the Mac that
   created the certificate.
4. Right-click the certificate (not the key) and choose **Export "Developer ID Application: …"**.
5. In the save dialog set **File Format** to **Personal Information Exchange (.p12)**, name it
   `developer-id.p12`, save it to the Desktop and click **Save**.
6. Enter a new password twice (this becomes `DEVELOPER_ID_P12_PASSWORD`) and click **OK**. macOS then asks
   for your Mac login password to allow the export; enter it and click **Allow**.
7. In Terminal, copy it as base64:

   ```bash
   base64 -i ~/Desktop/developer-id.p12 | pbcopy
   ```

   The clipboard now holds `DEVELOPER_ID_P12_BASE64`.

## 2. Create an App Store Connect API key

1. Go to <https://appstoreconnect.apple.com/access/integrations/api> and sign in with an account in the
   Brunch Development team that has the **Admin** role.
2. Make sure the **Team Keys** tab is selected. The first time, click **Request Access** and accept.
3. Copy the **Issuer ID** shown above the key list (a UUID). This is `ASC_API_ISSUER_ID`.
4. Click **Generate API Key** (or the **+** button next to **Active**).
5. **Name**: `Viewfinder GitHub notarization`. **Access**: **Developer**. Click **Generate**.
6. The new key appears in the list. Copy its **Key ID** (10 characters). This is `ASC_API_KEY_ID`.
7. Click **Download** on that row and confirm. You get `AuthKey_<KEYID>.p8` in Downloads. Apple lets you
   download it only once, so keep it somewhere safe, such as a password manager.
8. In Terminal:

   ```bash
   base64 -i ~/Downloads/AuthKey_*.p8 | pbcopy
   ```

   The clipboard now holds `ASC_API_KEY_P8_BASE64`.

## 3. Add the secrets to GitHub

1. Go to <https://github.com/BrunchDev/Viewfinder/settings/secrets/actions>, signed in as **BrunchDev**.
2. Click **New repository secret**. **Name**: `DEVELOPER_ID_P12_BASE64`. **Secret**: paste. Click
   **Add secret**.
3. Repeat for `DEVELOPER_ID_P12_PASSWORD`, `ASC_API_KEY_P8_BASE64`, `ASC_API_KEY_ID` and
   `ASC_API_ISSUER_ID`. The page then lists all five under **Repository secrets**.
4. Delete `~/Desktop/developer-id.p12` once the secrets are saved.

## 4. Cut a release

```bash
git tag v1.0.0
```

```bash
git push origin v1.0.0
```

The **Release** workflow on the **Actions** tab builds, notarizes (a few minutes each for the app, the
disk image and the CLI) and publishes a GitHub release with `Viewfinder.dmg`, `viewfinder-cli.zip` and
`SHA256SUMS.txt`. The version shown in the app comes from the tag.
