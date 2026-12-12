# Native feature tour

Record the paced `TourTests/testFeatureTour` journey against the local gauntlet:

```sh
scripts/feature-tour.sh --appearance dark --sim "Lab Tour"
scripts/feature-tour.sh --appearance light --sim ACE75798-D1BB-4A1B-878C-2A10EF761370 --no-build
```

The script starts the loopback fixture when needed, builds the UI-test bundle,
resets and records the simulator, and writes `.lab-output/tour-<appearance>.mp4`.
Use `--out <path>` to choose another destination.

The send beat keeps the keyboard visible while typing, flies the sent bubble
into the transcript, and streams the fixture reply in below it. The drawer
beat then pins two sessions and reorders them with a native long-press drag,
reveals the trailing **Delete** action and confirms the server-wide deletion,
and finishes with search.
