FROM python:3.12-alpine

WORKDIR /app
ENV DATA_DIR=/data
ENV PYTHONUNBUFFERED=1

COPY server.py storage.py qrcode_svg.py run.sh /app/
COPY static /app/static

RUN chmod +x /app/run.sh

CMD ["python3", "-u", "/app/server.py"]
