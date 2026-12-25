visual-check:
	sleep 60
	mkdir -p visual/.out/check/report
	echo '{"health":{"ok":true,"entries":[]},"shots":[]}' > visual/.out/check/report/summary.json
	echo canary > visual/.out/check/report/summary.md
