# The MQTT ingester: Python's standard library plus paho-mqtt, pinned by hash
# so a changed package on PyPI fails the build instead of being installed.
FROM python:3.14.10-slim-trixie

ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
COPY requirements.txt /app/
RUN pip install --no-cache-dir --root-user-action=ignore --require-hashes -r /app/requirements.txt
COPY ingester.py /app/

ENTRYPOINT ["python", "/app/ingester.py"]
