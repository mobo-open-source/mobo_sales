# Security policy

## Reporting a vulnerability

Please do not open a public issue. Email **mobo@cybrosys.com** with a
description, the steps to reproduce it and the app version.

## Supported versions

Security fixes are made for the latest released version.

## Good to know

- The saved sign-in is kept in the app's private storage on the device. It is not
  encrypted separately.
- **Server certificates are not verified.** On-premise Odoo servers often use
  self-signed certificates, so the app accepts any certificate. Connect only over
  networks you trust, and prefer a server with a valid certificate.
- `http://` servers are allowed for local networks. The password is then sent
  unencrypted, so prefer `https://`.
