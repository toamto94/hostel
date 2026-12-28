# Pushes one log record and one gauge over OTLP/HTTP every 5 s. The only
# resource attribute is service.instance.id, which keeps the replicas' series
# apart; hostel must attribute the data to a namespace from the connection.
url=http://hostel-daemon-collector.hostel.svc.cluster.local:4318
post() {
  curl -sS -o /dev/null -w "$1 %{http_code}\n" --max-time 5 \
    -H 'Content-Type: application/json' -d "$2" "$url/v1/$1"
}
resource="{\"attributes\":[{\"key\":\"service.instance.id\",\"value\":{\"stringValue\":\"$HOSTNAME\"}}]}"
while true; do
  now="$(date +%s)000000000"
  post logs "{\"resourceLogs\":[{\"resource\":$resource,\"scopeLogs\":[{\"logRecords\":[{\"timeUnixNano\":\"$now\",\"body\":{\"stringValue\":\"hostel-probe source=otlp probe_ns=$NS\"}}]}]}]}"
  post metrics "{\"resourceMetrics\":[{\"resource\":$resource,\"scopeMetrics\":[{\"metrics\":[{\"name\":\"hostel_probe_pushed\",\"gauge\":{\"dataPoints\":[{\"timeUnixNano\":\"$now\",\"asDouble\":1,\"attributes\":[{\"key\":\"probe_ns\",\"value\":{\"stringValue\":\"$NS\"}}]}]}}]}]}]}"
  sleep 5
done
