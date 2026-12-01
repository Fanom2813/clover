# Provider research

Compiled by `tools/build_providers.py` into `data/providers.json` (full record,
with each source's URL and verification date) and `src/catalog/providers.zon`
(what the app contains).

## Repositories used

Read on 2026-12-01.

| Repository | Used for |
|---|---|
| nejib1/Free-LLM, mvalentsev/awesome-free-ai-coding, surendranb/free-inference, pacocartones/free-llm-api-hub | providers, tiers, limit text |
| mnfst/awesome-free-llm-apis, for-the-zero/Free-LLM-Collection | providers, free models, per-model limits |
| vava-nessa/free-coding-models | providers, free models, audited free-tier text |
| tashfeenahmed/freellmapi | provider addresses; older per-model limits from its migrations, used only where nothing newer states one |
| open-free-llm-api/awesome-freellm-apis, mrlupien-ai/free-llm-apis | providers |
| OuterSpacee/free-ai-apis | free-tier text for providers already known |

Read and **not** merged:

- jtig37/free-llm-api-resources: last commit 2024-08, limits long out of date.
- amardeeplakshkar/awesome-free-llm-apis: marked "last verified March 2026".
- zebbern/no-cost-ai: mostly chat websites, with no API addresses or comparable limits.
- pawan.krd (a service, not a list): its pages answer automated requests with a
  bot check, and no published base URL or free limit could be confirmed, so it
  is not built in. *Add your own endpoint* takes it.

## Result

- 221 providers after deduplication, 840 models; 149 remote ones are callable.
- 452 of the callable providers' models are marked free.
- 67 callable providers have at least one numeric limit (requests or tokens per
  minute, hour, day or month). The rest keep the sources' words, or nothing.

## Method

- Deduplicated by API host, then by normalised name.
- Tier by majority of sources; ties take the more cautious reading.
- A number is taken only when a source states it with its window. Clauses about
  paid or post-top-up tiers are dropped; where one window is stated twice, the
  smaller is kept. This is text parsing and can be wrong: `data/providers.json`
  keeps every source's sentence.
- A provider-wide figure is dropped when its models are stated to differ.
- A model is "free" if a free-only list names it or its id says so; on
  OpenRouter and Kilo only the latter.
- Dates are the **sources'**. Clover has not verified limits with accounts, and
  sources disagree (one calls Mistral's free API retired; others still list it).

## What is built in, and what is asked for

Built in: which providers there are, their addresses, tier and limits, and a
few facts about models that their own lists do not give (a limit, or that one
is free though its id does not say). Asked for with `GET /models`: which models
exist, their context size and price. Discover runs on connecting, and lists of
connected providers older than a day are renewed in the background.

A model is shown as free if its price is zero, its id says so, or a source says
so. Where a provider prices some models at zero and not others, a price
overrides a bare "free" from a source, but not a stated free-tier limit.
Rotation picks free models: the catalog-ranked ones first, then by context
size. Where prices are listed and nothing is free, it picks none.

Checked live without keys on 2026-12-01 (OpenRouter, Kilo, OVHcloud, LLM7,
NVIDIA, SambaNova). 64 of 149 providers listed models without a key.

## Installed agents

`claude`, `codex` and `opencode` are offered as providers when found. See
`architecture.md`. They use their own sign-ins through their own programs.

## Authentication

| Method | Support |
|---|---|
| API key | every provider |
| Browser sign-in (OAuth PKCE) | OpenRouter ([docs](https://openrouter.ai/docs/guides/overview/auth/oauth)) |
| None | providers the sources mark keyless, and local servers |

Clover never reads or reuses another vendor's consumer sign-in. Installed
agents are run as themselves; Clover sees only their answers.

## Refreshing

Clone the repositories above into one folder, then:

```sh
python3 -I tools/build_providers.py <folder>
```
