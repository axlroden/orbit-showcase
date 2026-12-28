# zitadel

Layout: `deployment.yaml` (core, `zitadel start`), `setup-job.yaml` (init and setup, once per image
or config), `login-deployment.yaml` (patched login v2, see `login-image/`). Config is `zitadel.env`.
`device-redirect.yaml` has Traefik send the device sign-in address core hands out (`/device`) to
login v2's device page, since core has no setting for it.
`message-texts-job.yaml` and `kubernetes-oidc-job.yaml` write instance and project settings through
the API with the setup token (`setup-pat.sops.yaml`, machine user `zitadel-setup`, an instance
owner in the `platform` organization). Nothing else reads that token; nova has its own, limited to
managing the hotel users of organization `nova`, which owns no project and gets only Acme's
`manager` and `viewer` roles through a project grant. The login UI reaches core as machine user
`zitadel-login` (`IAM_LOGIN_CLIENT`), also in `platform` (`login-secret.sops.yaml`). Nothing that
holds an instance role, and no account that may hold a `kubernetes` role, belongs outside
`platform`; no account that holds an app's admin role belongs in `nova`.

## Email footers

v4.20.0 has no `Footer` text in `en`, so rendering an invite, password-reset or password-change mail
logged `missing translation` with the whole template args map, **the one-time `Code` included**.
A Job (`message-texts-job.yaml`) writes a footer for every message type as an instance
custom text (admin API `PUT /admin/v1/text/message/<type>/en`), and Fluent Bit drops the line as a
second layer (`infrastructure/controllers/monitoring/fluent-bit.yaml`). The Job is the only editor of the `en` message
texts: every run writes default text plus footer, so a console edit is overwritten. SMS texts have
no footer and are not set. `de` custom texts (from setup) have an empty footer: not live while the
instance default is `en`, but the first language to add here if German is ever enabled. Any new
message type or language needs the same footer, or the warning (and the leak) comes back. Check after a ZITADEL
upgrade: `kubectl -n zitadel logs deploy/zitadel | grep -c 'missing translation'` must stay 0 after
an invite and a reset to a test inbox.

A code that reached a log is burned. Re-issue it (reset or invite resend) and say so to the user.

## A user stuck in `USER_STATE_INITIAL`

The login v2 app refuses an INITIAL user everywhere (`Initial User not supported` at the login name
step, `User Initial State is not supported` on set-password), even after a valid invite code. Only
`HumanInitializedCheckSucceeded`, lock + unlock, or reactivate clear the state in core.

A human created with an unverified email and no password is INITIAL. nova's invite
(`internal/zitadel/client.go` `CreateUser`) does exactly that. To list them:

```
curl -s -X POST https://auth.example.com/v2/users -H "Authorization: Bearer $PAT" \
  -H 'content-type: application/json' \
  -d '{"queries":[{"stateQuery":{"state":"USER_STATE_INITIAL"}}]}'
```

Recovery (v2 API, `$ID` = user id):

1. Verify the email: `POST /v2/users/$ID/email/verify` with the invite code, or
   `POST /v2/users/$ID/email` with `{"isVerified":true}` (admin set).
2. Set a throwaway password: `POST /v2/users/$ID/password` with
   `{"newPassword":{"password":"<random>","changeRequired":true}}`.
3. Lock then unlock: `POST /v2/users/$ID/lock`, then `POST /v2/users/$ID/unlock`. The user is now
   `USER_STATE_ACTIVE`.
4. Send a password reset: `POST /v2/users/$ID/password_reset` with `{"sendLink":{}}`. The user sets
   their own password from the mail.

Never paste a code or reset link into a ticket.

The `kubernetes` project, its roles and the `kubectl` application, in the `platform` organization,
are created by a Job (`kubernetes-oidc-job.yaml`).
