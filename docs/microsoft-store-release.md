# Release WinShot on GitHub and the Microsoft Store

## Set up Partner Center once

1. Start at [storedeveloper.microsoft.com](https://storedeveloper.microsoft.com/). Choose **Get started for free** and **Individual developer** ($0). Sign in and complete identity verification.
2. In Partner Center, create an **MSIX** app and reserve **WinShot X**. Under **Product identity**, copy the package identity name, publisher (including `CN=`), publisher display name and Store product ID.
3. On Windows, install the .NET 8 SDK, Visual Studio C++ x64 build tools and Windows 11 SDK. For WinShot X, keep the reserved identity name and publisher CN. Confirm that Partner Center shows **Kal Voe** as the verified publisher display name before tagging a release. Run this from the repo root in PowerShell.

   ```powershell
   .\tools\build-msix.ps1 -PublisherDisplayName 'Kal Voe'
   ```

4. Upload the unsigned MSIX from `artifacts\msix` under **Packages**. Complete the listing, screenshots, privacy details, pricing and age rating. Explain the restricted capability in the certification notes. “WinShot uses runFullTrust for global hotkeys, screen capture and its Edit with WinShot command in File Explorer.” Submit manually and wait for the first release to go live.
5. In Partner Center account settings, associate your Microsoft Entra tenant. Under **User management → Microsoft Entra applications**, add an application with the **Manager** role. Create a client secret and save its **value**. Copy the tenant ID, application (client) ID and Partner Center seller ID. See [Microsoft’s GitHub Actions setup](https://learn.microsoft.com/en-us/windows/apps/publish/msstore-dev-cli/github-actions).
6. In GitHub, open **Settings → Secrets and variables → Actions → New repository secret**. Add these seven secrets, one per value. Add the product ID last to enable submission.

| Source | Repository secrets |
| --- | --- |
| Product identity | `MSSTORE_IDENTITY_NAME`, `MSSTORE_PUBLISHER` |
| Partner Center account | `MSSTORE_SELLER_ID` |
| Microsoft Entra | `MSSTORE_TENANT_ID`, `MSSTORE_CLIENT_ID`, `MSSTORE_CLIENT_SECRET` |
| Store product ID | `MSSTORE_PRODUCT_ID` |

## Publish updates

Choose a higher version than the last Store upload. From the commit you want to release, run `git tag v1.6.1` then `git push origin v1.6.1` with your new version. GitHub publishes the installers, checksum, ZIP and unsigned MSIX. With the product ID set, the workflow also submits that MSIX to Microsoft for certification and signing. Use the EXE for direct installs.

For a manual run, open **Actions → release → Run workflow**, enter an existing tag and select **both**, **github** or **store**. Check Partner Center before retrying a submission. Microsoft controls certification and publication timing.
