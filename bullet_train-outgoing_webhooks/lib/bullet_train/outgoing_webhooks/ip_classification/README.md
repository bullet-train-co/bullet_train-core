# Vendored IANA Special-Purpose Address Registries

`BulletTrain::OutgoingWebhooks::IpClassification` reads these files to decide
which IP addresses an outgoing webhook may connect to.

| File | Source | Registry `updated` date |
| --- | --- | --- |
| `iana-ipv4-special-registry-1.csv` | https://www.iana.org/assignments/iana-ipv4-special-registry/iana-ipv4-special-registry-1.csv | 2025-10-09 |
| `iana-ipv6-special-registry-1.csv` | https://www.iana.org/assignments/iana-ipv6-special-registry/iana-ipv6-special-registry-1.csv | 2025-10-09 |

Both were downloaded on 2026-11-19 and are byte-for-byte copies of IANA's CSV
exports. Don't edit them by hand. The date appears in each registry's XML
version (`<updated>`), linked from https://www.iana.org/assignments/iana-ipv4-special-registry/
and https://www.iana.org/assignments/iana-ipv6-special-registry/.

The classifier reads the `Address Block`, `Name`, `RFC` and `Globally Reachable`
columns. Footnote markers such as `[1]` are ignored. Every block is blocked,
including those whose `Globally Reachable` value is `True`, except the
IPv4-mapped, NAT64, 6to4 and Teredo blocks, whose addresses are judged by the
IPv4 addresses they embed. The `Globally Reachable` value is kept on each
`RegistryEntry` for reference only.

## Updating

```bash
cd bullet_train-outgoing_webhooks/lib/bullet_train/outgoing_webhooks/ip_classification
for family in ipv4 ipv6; do
  curl -sSfLO "https://www.iana.org/assignments/iana-$family-special-registry/iana-$family-special-registry-1.csv"
done
curl -sSfL https://www.iana.org/assignments/iana-ipv4-special-registry/iana-ipv4-special-registry.xml | grep -m1 '<updated>'
curl -sSfL https://www.iana.org/assignments/iana-ipv6-special-registry/iana-ipv6-special-registry.xml | grep -m1 '<updated>'
```

Then:

1. Update the dates in this file and `REGISTRY_DATE` in `../ip_classification.rb`.
2. Run `test/lib/bullet_train/outgoing_webhooks/ip_classification_test.rb`. It
   fails if the data has a block that its table doesn't list, so a new entry
   can't slip in unreviewed. Add a row for each new block, with a sample
   address and whether it should be allowed, and check its footnotes on the
   IANA page.
