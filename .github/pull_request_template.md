## What and why

<!-- One concern per pull request. Explain why, not only what. -->

## Checklist

- [ ] `tests\Invoke-Tests.ps1` passes on Windows PowerShell 5.1 and PowerShell 7
- [ ] Site changes: `node --test tests/site/*.test.mjs` passes
- [ ] Every changed file is 7-bit ASCII (no em or en dashes, curly quotes or ellipsis glyphs)
- [ ] Vendor-neutral: no company, client or person-specific names, hosts, URLs or paths
- [ ] Safety rules kept; no safety test skipped or weakened
- [ ] New or changed cleanup paths are graded in docs/MEASUREMENTS.md (only M paths ship enabled)
- [ ] Docs and CHANGELOG.md updated where behavior changed
