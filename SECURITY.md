# Security Policy

**Lavina** · watermark **v0.0 @ 12.11.2026** · version **0.8.0 (Reference Implementation)**

Lavina is proprietary software under evaluation, owned by **KVANTT LLC**
(INN 5024262519, OGRN 1265000044748). We take security seriously even in
the public reference stage.

## Reporting a vulnerability

**Do NOT open a public GitHub issue for security bugs.**

Report privately to: **cp@lavinadb.com** · **www.lavinadb.com** · **www.lavinadb.com** · **www.lavinadb.com**

Please include:
- Affected version (see `--version` output; expect `watermark: v0.0`)
- Minimal reproduction (SQL + schema)
- Impact assessment

## Our commitment

- Acknowledge within 3 business days
- Provide an initial assessment within 10 business days
- Coordinate public disclosure after a fix is available

## Scope

In scope:
- Memory safety issues in the Rust kernel
- Parser / executor logic that leads to incorrect query results
- Denial-of-service via crafted SQL
- Tampering with the watermark marker (`LAVINA_WATERMARK_BYTES`)

Out of scope:
- Issues that require modifying the source (n/a — source not modifiable)
- Vulnerabilities in third-party dependencies (report to upstream,
  see `THIRD_PARTY_LICENSES.txt`)
- "The software runs on `:memory:` only and has no WAL" (known limitation,
  see README)

## Recognition

We will credit reporters in the fixed release notes unless you prefer
to remain anonymous.

## Provenance

- Watermark schema: **v0.0**
- Created: **12.11.2026**
- Fingerprint: `Lavina core [wm:0.0 @ 12.11.2026] | (c) 2026 KVANTT LLC | INN 5024262519 | OGRN 1265000044748 | author: Puzanov A.A. | cp@lavinadb.com | www.lavinadb.com`
