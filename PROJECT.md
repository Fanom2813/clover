# Clover — Project Specification

## 1. Project Overview

Clover is an ultra-lightweight, genuinely native desktop AI application that aggregates AI providers offering free access and intelligently rotates between them to maximize available AI usage.

It brings multiple AI providers, models and authentication methods into one unified workspace.

The interface should closely reproduce the design and experience of [T3 Code](https://github.com/pingdotgg/t3code), implemented using a genuinely native UI framework.

Clover provides AI chat, provider management, intelligent routing, usage monitoring, MCP, skills, custom agents and native system tray chat.

## 2. Core Objectives

- Extensive catalog of free AI providers and models.
- Support API keys, OAuth, browser authentication and other provider authentication methods.
- Automatic provider rotation and intelligent failover.
- Model discovery and selection.
- Comprehensive usage and quota dashboard.
- Unified AI chat interface.
- MCP server integration.
- Skills management and execution.
- Custom AI agents.
- Native system tray with compact chat.
- Local-first storage and configuration.

## 3. Mandatory GitHub Research

Before implementation, the agent MUST investigate:

**Provider discovery:**

1. https://github.com/open-free-llm-api/awesome-freellm-apis
2. https://github.com/nejib1/Free-LLM
3. https://github.com/mvalentsev/awesome-free-ai-coding
4. https://github.com/mrlupien-ai/free-llm-apis
5. https://github.com/surendranb/free-inference

These are starting points. Discover and investigate at least six relevant repositories in total, preferably more.

Prioritize recent, actively maintained projects. Search GitHub, investigate their source code, provider catalogs, authentication methods, model definitions and quota information. Follow relevant references to discover additional projects.

Consolidate the findings into the most comprehensive practical provider database possible.

Deduplicate providers, preserve source references and record verification dates. Distinguish permanent free tiers from trials, promotional credits and temporary offers.

**UI reference:**

https://github.com/pingdotgg/t3code

The agent MUST clone and closely study this repository, including its actual UI implementation, layout, components, interactions, navigation, typography, icons and visual hierarchy.

Reproduce its experience as closely as possible using native components. Do not embed its web implementation.

## 4. Performance — Absolute Priority

Performance is non-negotiable.

Clover must be optimized to the greatest technically achievable extent in three areas:

**Binary size**
- Minimize executable and installation size.
- Eliminate unnecessary dependencies and bundled resources.
- Investigate every meaningful size optimization.

**Memory**
- Minimize idle and active memory consumption.
- Prevent memory growth during extended conversations.
- Use efficient data structures and resource management.
- Avoid unnecessary background processes and allocations.

**Speed**
- Maximize startup, rendering, navigation, database, streaming and execution speed.
- Eliminate unnecessary computation and overhead.
- Continuously identify and optimize bottlenecks.

There are no arbitrary acceptable performance ceilings.

Continuously benchmark, profile and optimize. Do not declare completion while meaningful optimization opportunities remain unexplored. Provide measurable evidence of results.

## 5. Technical Freedom

The agent has full responsibility for researching and selecting:

- Programming language.
- Native UI framework.
- Database.
- Storage architecture.
- Libraries and dependencies.
- Networking implementation.
- Provider architecture.
- Compilation and packaging configuration.

Do not assume SQLite, Rust or any other technology is mandatory.

Research and benchmark alternatives. Choose the most efficient suitable technologies based on binary size, memory consumption, execution speed, reliability and compatibility.

## 6. Native Application Requirements

Clover MUST be genuinely native.

Strictly prohibited:

- Electron.
- Tauri.
- WebViews.
- Embedded browsers.
- Docker dependency.
- Unnecessary external runtimes.

Support macOS, Windows and Linux.

Provide native system tray functionality, native interactions and a compact chat interface.

## 7. UI and Design

Closely reproduce the T3 Code interface and experience.

The agent must independently research and select the most appropriate native UI framework and its recommended component, icon and rendering libraries.

Use modern icons and components supported by the selected framework.

### Typography — Mandatory

Use Vercel's **Geist font family**, comprising all four families:

- **Geist Sans:** Primary interface typography, body text, navigation and general content.
- **Geist Mono:** Code blocks, technical information, token counts, model identifiers and usage statistics.
- **Geist Pixel:** Selective decorative elements and distinctive visual accents.
- **Geist Serif:** Headings, selected titles and editorial emphasis.

Integrate all four consistently into Clover's design system.

Use appropriate font weights and sizes for each context. The typography should feel intentional and cohesive rather than randomly mixing fonts.

Prefer locally bundled font assets where appropriate to ensure consistent rendering without network access. Optimize font packaging and avoid unnecessary font weights or duplicate assets.

The agent must verify native framework compatibility and use the most efficient integration method.

## 8. Credential Security — Mandatory

All API keys, OAuth tokens, refresh tokens and provider secrets MUST use operating system secure credential storage.

- macOS: Keychain.
- Windows: Windows Credential Manager.
- Linux: Secret Service or compatible secure credential store.

Never store credentials in plaintext, SQLite or ordinary configuration files.

Never expose credentials in logs.

If secure OS storage is unavailable, communicate the problem rather than silently falling back to plaintext.

## 9. Code Organization

The agent must organize the codebase according to the conventions and best practices of the selected programming language and framework.

Requirements:

- Clear modular architecture.
- Separation of concerns.
- Reusable components.
- Independent provider adapters.
- Separation of UI and application logic.
- Maintainable database and persistence layer.
- Consistent naming conventions.
- No unnecessary abstractions or duplicated code.
- Clear documentation of important architectural decisions.

Prioritize clean, maintainable code without compromising performance.

## 10. Development Principles

- Research before implementation.
- Keep provider discovery separate from provider execution.
- Keep provider integrations modular.
- Respect provider terms, quotas and rate limits.
- Never invent provider information or quota figures.
- Distinguish confirmed usage from estimates.
- Load resources only when needed.
- Keep conversations and application data local where possible.
- Use secure credential storage.
- Avoid unnecessary processes and dependencies.
- Test functionality and performance continuously.
- Never implement fake or placeholder features.
- Never sacrifice mandatory performance requirements to accelerate development.

## 11. Definition of Done

Clover is complete only when:

1. Comprehensive provider research is completed, including at least six relevant GitHub repositories.
2. The provider database is extensive, deduplicated and traceable to its sources.
3. T3 Code has been studied and its UI closely reproduced.
4. All four Geist font families are integrated appropriately.
5. The application is genuinely native with no prohibited technologies.
6. Provider authentication and intelligent rotation work reliably.
7. Usage and quota monitoring work.
8. Chat, MCP, skills and agents are operational.
9. Native system tray and compact chat work.
10. All credentials are securely stored at OS level.
11. The codebase is properly organized and maintainable.
12. Binary size, memory consumption and execution speed have been exhaustively optimized.
13. Performance testing and optimization results are documented.

**Ultimate objective:** Build the most capable, lightweight and efficient native AI workspace possible, bringing the fragmented free AI ecosystem into one unified application.
---

## Implementation status (2026-12-01)

Current focus: macOS only (see `AGENTS.md`).

The requirements above are unchanged. What has been built, and what is not yet
verified or implemented, is recorded in `README.md`,
`docs/architecture.md`, `docs/providers.md`, `docs/performance.md` and
`docs/limitations.md`. Of the Definition of Done, not yet met: nothing has been
run on Windows or Linux (items 6, 9, 10 are proven on macOS only), no
authenticated real-provider account has been exercised, and the optimisation
opportunities listed in `docs/limitations.md` remain open (item 12).
