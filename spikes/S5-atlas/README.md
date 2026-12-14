# S5 atlas spike (throwaway)

`s5atlas.exe`: two test windows + Notepad (+ Explorer at 30 s), captured with
Windows.Graphics.Capture into a full-screen atlas swapchain, presented as a
click-through topmost overlay (no second monitor with viogpu3d). Findings:
`docs/spikes/S5-atlas.md`. Build: `S5TAG=v5 ./build.sh` (log name
`S5OUT:\s5v5.txt`). Superseded by the agent's `capture` crate (WP5.4).
