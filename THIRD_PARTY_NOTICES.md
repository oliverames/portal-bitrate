# Third-party notices

## ps5-portal-high-bitrate

The wire logic in `Packages/PortalCore/Sources/PortalCore` is a port of parts of
<https://github.com/atameric/ps5-portal-high-bitrate> (commit `4430daa`): the
startup-request edit and checksum from `portal_active_probe.py`, the protobuf
readers from `protocol.py`, the ARP frames from `portal_auto.py`, and the
address rules from `portal_windows_network.py`. The golden test packets follow
its `tests/test_probe.py`.

MIT License

Copyright (c) 2026 atameric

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
