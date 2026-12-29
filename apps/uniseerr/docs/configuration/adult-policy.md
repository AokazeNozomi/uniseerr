# Adult Content Policy

UniSeerr is **SFW by default**. Adult content is governed by a single policy evaluated on every request:

```text
effectiveAllowAdult = settings.allowAdultContent && user.allowAdult
```

## Two-Layer Enforcement

1. **Global toggle (`Settings → General & Webhooks → Allow Adult Content`)**: Off by default. When disabled, no user — including administrators — sees adult content or `18+` controls.
2. **Per-user permission (`Settings → Users & Quotas → Allow Adult (18+)`)**: Off by default for new users. Admins grant it individually per account.

## Surfaces Enforced

The `AdultPolicy` check is enforced consistently across:

- Discover rails and `18+` badges
- Omnisearch results
- Library listings
- Metadata extensions and repository entries (`contentRating: "adult"`)
- Override rules, title blocklist, and media issues (monotonically ratcheted to adult)
- Cover proxy endpoints
- Outbound notification webhooks (separate SFW and Adult destinations)
