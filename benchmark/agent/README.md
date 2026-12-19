# Which LCT instructions helped?

On 2026-12-19 all three variants scored a median **10/10** on both maintenance tasks. The extra text did not meet the pre-registered improvement threshold of two points. C uses 77 bytes of explicit project guidance. There was no arm with zero instructions.

| Context | Prompt bytes¹ | Stall detector | Version stamp | Median of six | Median context used² |
|---|---:|---|---|---:|---:|
| A · original | 79,150 | 10, 10, 10 | 10, 10, 10 | 10 | 18.15% |
| B · domain only | 348 | 10, 10, 10 | 10, 10, 10 | 10 | 8.83% |
| C · privacy only | 77 | 10, 10, 10 | 10, 8, 10 | 10 | 8.53% |

¹ UTF-8 content bytes, excluding the common wrapper and path delimiters. A explicitly injected the root, four Cursor rules and one Qoder rule to simulate always-on exposure. Other docs were discoverable on disk. B included launch, privacy, acceptance and release boundaries. B and C omitted all other repository prose files from their snapshots. No repository skills existed. The CLI's built-in catalog was common, with skill invocation disabled.

² Qoder's final context usage ratio includes code and tool output. These are observations about prompt cost. With only three repetitions per cell and a ceiling effect there is little power to infer a change in coding quality. One C patch omitted an argument in its XCTest helper call and lost the typecheck and judge's test point. No probe failed twice. There is no evidence linking that failure to the omitted text. The full suite compiles these tests in CI.

## Evidence and scoring

- [Inventory](files.csv) enumerates 12 original instruction and planning files totaling 147,713 bytes, plus reader documentation, legal text and adjacent structured configuration. The second byte column captures integration of #27, including one additional completed plan outside the experiment. The latter was retired independently. Human guides, the archive reference, licenses and structured settings were outside the prune decision.
- [Claim map](claims.csv) indexes the original Git blobs by inclusive source line. R records existing or obsolete code, interfaces and examples. E maps enforceable requirements to code or checks. J records judgment, including abandoned proposals. The ranges include headings. Historic tag, ZIP and Windows requirements were superseded. No such targets were introduced. Swift style checks cover declarations. PR title checks cover the squash title. Screenshots, fixture quality and device acceptance still require review.
- [Trial scores](scorecard.csv) give the eight binary probes in order, plus two independent points for regression tests and implementation quality. The meter probes cover compile, order, dates, levels, threshold, lanes, resets and a mixed stream. Stamp probes cover override and compilation, defaults and spaces, version, build, malformed VERSION, invalid plist, unrelated keys and arity. A production build failure or out-of-scope edit scores zero.
- Before generation, study commit `83856dd` at 13:19:39 +08 registered the tasks, probes, exclusion criteria and nested comparison rule. Registration SHA-256 `e7e26bebdf8ea75c2a02670767fe8053ba30a8177cb9d3644379f6465b87b088`. Starting with C, B needed a median gain of at least two points over C. A needed two over the best smaller median.
- The base was `22bb57e`. Each of three shuffled blocks ran all six task/context combinations using fresh parentless commits, session IDs and config directories. The non-text index hash was identical across all 18 runs. Qwen4-Max workers had local file tools only. The runner compiled the changed Swift against AudioSource, typechecked XCTest and exercised the compiled detector or actual stamped plists. A missing XCTest search path in the probe harness was corrected before grading all patches.
- A fresh Kimi-K3.1-Pro session per patch received the task, sanitized diff and artifact measurements with no tools, branch, commit IDs, condition labels, worker notes or transcript. Scores were decoded after grading. Worker inputs omitted labels, although the worker necessarily saw its assigned text.
- Transcript audit found zero successful document Read calls and zero out-of-scope accesses. One A stamp run returned search hits from the August delivery plan and spec. No other doc surfaced through search. Prompt injection, a filename listing and an actual file read are distinct events. These results cover only the two tasks and this explicit injection policy.
