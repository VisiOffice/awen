FROM postgres:17-alpine
RUN apk add --no-cache python3 ca-certificates
WORKDIR /app
COPY backup.py /app/backup.py
USER postgres
ENTRYPOINT ["python3", "-u", "/app/backup.py"]
