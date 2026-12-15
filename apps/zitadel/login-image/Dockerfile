# zitadel-login with the 2FA page patched so a password manager ties the TOTP
# code to the login it just filled. Upstream ships the app as a built
# Next.js bundle, so patch.mjs edits the built chunks and FAILS THE BUILD when
# the pattern is not found: an unpatched image is never published silently.
# Keep the tag in step with apps/zitadel/deployment.yaml (core and login must be
# one version); the unpublished zitadel-login-image check checks it.
FROM ghcr.io/zitadel/zitadel-login:v4.20.0
COPY --chown=1001:1001 patch.mjs /tmp/patch.mjs
RUN node /tmp/patch.mjs /app/apps/login/.next && rm /tmp/patch.mjs
