# Windows root certificates the Mac lacks

Wine fills a Wine setup's Windows root list from the Mac's. Windows trusts more roots (Microsoft's root list, which
Windows Update downloads when a certificate chain needs one). A program that checks a signature made under a root the Mac
dropped fails in Wine where Windows passes: EA's installers of older games ("Incomplete code-signing certificate chain"),
signed under VeriSign Class 3 Public Primary Certification Authority - G5.

The engine (`ensure_windows_roots` in `engine/launch.py`) adds the missing ones of these to each setup's
`HKLM\Software\Microsoft\SystemCertificates\Root`, each limited to the uses Microsoft's list gives it (code signing,
timestamping and others; never one it does not list). It never removes or changes a root. `MGT_WINDOWS_ROOTS=0` turns it off.

**What is here:** the roots in Microsoft's list (`authrootstl.cab`, 2025-11-06, its signature checked up to Microsoft
Root Certificate Authority 2010) that Windows trusts for code signing or timestamping and that macOS 27.2 does not
have: 46 trusted without limits and 47 trusted for certificates issued before a date (Wine can't apply that date).
Roots Windows no longer trusts are left out. `roots.json` holds what Microsoft's list says about each.

**Where from:** each `<sha1>.crt` was downloaded from Microsoft's root update server
(`http://ctldl.windowsupdate.com/msdownload/update/v3/static/trustedr/en/<sha1>.crt`) and checked against its SHA-1.

**To update:** `app/scripts/windows_roots.py list <work folder>`, then `fetch` with the chosen SHA-1s into this folder.
Public certificates of certification authorities; nothing here is secret.
