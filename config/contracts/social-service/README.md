# Social v2 relationship-event schemas (copy)

Copied unchanged from `Team-JEGL/ai-team` main at `f459f9a9cb11b8d491c3c510406a06f52fdccbf8`:

- `schemas/social.relationship.{follow-created,follow-deleted,follow-requested,block-created,block-deleted}.v2.schema.json`
  from `contracts/common-platform/e1-v0.1.0/social-service/events/schemas/`
- `schemas/cloudevent-envelope-1.1.0-proposed.schema.json`
  from `contracts/common-platform/e1-v0.1.0/platform-common/schemas/`
- `examples/<type>/` from `contracts/common-platform/e1-v0.1.0/social-service/events/examples/`

The MN56 Social/Content E2E validates the relationship events it observes on Kafka
against these schemas (`scripts/mn56-event-schema.mjs`, ajv 2020-12 pinned by
`scripts/mn56-event-schema/package-lock.json`). `scripts/mn56-social-events-check.sh`
checks offline that every `valid-*` example passes and every `invalid-*` example fails.
Refresh the copy from ai-team when the contract changes and update the commit above.
