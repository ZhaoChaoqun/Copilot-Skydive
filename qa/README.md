# Keynote QA

Inspect the eight scenarios without a live socket, desktop automation or audio playback:

```sh
python3 qa/qa_runner.py --suite full --dry-run
python3 -m pytest qa/tests -v
```

For a live run, start the app with `SKYDIVE_QA_AUDIO_IPC=1`, `--qa-sandbox-mode` and
`--qa-control-socket /tmp/skydive-qa.sock`. Use the same socket in the runner:

```sh
python3 qa/qa_runner.py --suite full --qa-control-socket /tmp/skydive-qa.sock --open-sandbox --mirror-audio
```

- `smoke` runs S01, S02, S04, S06 and S08. `full` adds S03 (offline mail), S05
  (seek and pause on the yellow star, 10 ≤ t < 15 seconds) and S07 (TextEdit).
  `extended` runs S09 (2048 + flower multitask), S10 (offline Web Audio piano),
  S11 (mini-Excel expense audit), S12 (dual-day calendar drag-and-drop) and
  S13 (procurement comparison & confirmation guard). `all` runs S01–S13.
  Use `--scenario S05` or `--scenario S10` for a single case.
- WAV files are read from `~/.copilot/skydive-qa-fixtures/` or `--fixtures-dir`.
  `--mirror-audio` also plays each injected cue through system audio for recording,
  including quiet narration at its configured gain. Without it, each cue keeps its
  own `mirror_audio` setting. The cue log records the effective setting.
- Live runs reset the app and restage local fixtures under `/tmp/skydive-qa-sandbox/`.
  `--open-sandbox` opens local HTML in the default browser and the notes copy in
  TextEdit. Without this flag, the operator must put the correct window in front.
  `--cleanup-sandbox` removes staged files after each scenario, not run bundles.
- `snapshot_after_turn_end` records the completed turn under the action's step ID.
  Use `capture_ui_snapshot` instead to sample immediately after an action.
- `--audit` checks each evidence bundle. Use `--allow-no-recording` if the recorder
  archives its MOV separately. S04 and S06 correlate the completed-turn snapshots
  with successful drawing arguments. Missing evidence cannot establish a pass.
  Browser fixtures expose `window.getQAState()` for independent outcome checks;
  the app's UI snapshot alone does not contain the browser DOM or media position.
