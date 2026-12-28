# Writes a log line every 5 s and serves one Prometheus metric on :8080.
# The .txt suffix makes busybox httpd answer with text/plain, which the
# Prometheus receiver accepts.
mkdir -p /tmp/www
printf '# TYPE hostel_probe_scraped gauge\nhostel_probe_scraped{probe_ns="%s"} 1\n' "$NS" > /tmp/www/metrics.txt
httpd -p 8080 -h /tmp/www
while true; do
  echo "hostel-probe source=stdout probe_ns=$NS"
  sleep 5
done
