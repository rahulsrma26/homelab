# report: the daily report's facts for n8n (report.py: standard library only, read-only)
FROM python:3.13-alpine@sha256:9ef1a599f863231c3d91e941389bfdc4a2d6070557243d54df1a4e57015b960e
COPY report.py /app/report.py
USER 1000:1000
EXPOSE 8099
HEALTHCHECK --interval=30s --timeout=5s --start-period=10s CMD wget -qO /dev/null http://127.0.0.1:8099/healthz || exit 1
CMD ["python3", "-u", "/app/report.py"]
