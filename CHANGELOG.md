# Changelog

## 0.3.72 (unreleased)

- fix(mind-growth): write the repair-dispatched marker only at `revision_ready`, not on every advance, so a failed advance no longer permanently blocks the dispatch (orchestrator.rb).
- fix(mind-growth): make the frozen-context baseline custody-complete — `build_evaluation_record` now embeds the real `SourceSnapshot#digests` (`evidence.source_snapshot` + `binding.source_snapshot.source_digests` with verification deps), uses 3-key top-level counts `{examples, failures, pending}` for `summary?`, and maps example opaque ids to the suite `opaque_example_id` by example index (`load_required_checks` + `extract_example_index` helpers).
- fix(mind-growth): add `Contract::Validation#evaluate_candidate` public wrapper for the candidate-based spec re-run.
- docs(mind-growth): NATIVE_INTEGRATION.md — successor-comparison + frozen-context baseline driver notes.

## 0.3.71

- fix(mind-growth): move repair marker after advance + validate evidence format in stale check.

## 0.3.70

- fix(mind-growth): produce SpecRunner-compatible evidence in evaluation record.
