# Third-Party Notices

Gengchou contains modified material from, or was informed by, the
following open-source projects.

## CodeZeno/Claude-Code-Usage-Monitor

- Source: https://github.com/CodeZeno/Claude-Code-Usage-Monitor
- Baseline: v1.4.8, commit `9b29972`

Copyright (c) 2025 Craig Constable

The original copyright notice and complete MIT License are preserved in
[LICENSE](LICENSE). The application icon and the original taskbar-widget code
originate from this project.

The current `main` branch starts from a snapshot of upstream v1.4.8
(`9b29972`) and has since developed independently as Gengchou (with isolated
executable, window class, `%APPDATA%\Gengchou` settings directory,
`%LOCALAPPDATA%\Gengchou` diagnostics/updates directory, and independent
GitHub Releases). No ongoing synchronization with upstream is planned. See
[docs/RELEASE_HISTORY.md](docs/RELEASE_HISTORY.md) for historical tag
comparison anchors.

## jens-duttke/usage-monitor-for-claude

- Source: https://github.com/jens-duttke/usage-monitor-for-claude
- Reference commit: `a3503e9a49c0028d8c5db6897dcd3964746bdd15`

Elements of the tray-icon presentation and Claude OAuth usage polling,
caching, cooldown, HTTP 429 handling, and the hidden `claude update`
credential-recovery pattern were adapted from or informed by this project.

MIT License

Copyright (c) 2026 Jens Duttke

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.

## Lobe Icons

- Source: https://github.com/lobehub/lobe-icons
- Packages: `@lobehub/icons-static-svg` and `@lobehub/icons-static-png` 1.93.0
- Pinned SVG source commit: `49ea6caba8ca1fadd56e7bc918cddcdc1f05aae1`

The detail popup, taskbar badges, and floating monitor use SVG provider marks
and generated 8x-supersampled, exact-DPI PNG tiles for Claude, OpenAI,
Antigravity, and Grok from this icon set. The marks themselves remain
trademarks of their respective owners.

MIT License

Copyright (c) 2023 LobeHub

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
