# certdeploy.ps1 on Windows

This runs [certdeploy.ps1](https://ssl.redbit.net/deploy/iis) on GitHub's Windows Server 2022 and 2025, with real IIS, a
real certificate store and a real Task Scheduler. It checks setup, renewals, a certificate whose key doesn't work, one
that IIS refuses, a site that lost its certificate, a token that stops working, a server that can't be reached, and
removal. After each, it compares the certificate that IIS serves.

It starts on every push, and by hand: open Actions, pick the workflow, and click Run workflow. A run's summary lists
what failed, and its log has the event log and the bindings.

It never contacts ssl.redbit.net. `test/api.py` answers instead, with certificates made during the run. The tokens in
the test are made up, and the workflow needs no secrets.

To test a newer certdeploy, replace `certdeploy.ps1`, and put its SHA-256 in `certdeploy.ps1.sha256`.
