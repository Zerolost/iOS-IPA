FROM python:3.12-slim
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
WORKDIR /app
COPY requirements.txt /app/requirements.txt
RUN pip install --no-cache-dir -r requirements.txt && useradd --uid 10001 --create-home devin && mkdir /data && chown 10001:10001 /data && chmod 700 /data
COPY server /app/server
COPY frontend /app/frontend
USER 10001:10001
EXPOSE 8765
VOLUME ["/data"]
ENTRYPOINT ["python", "-m", "server"]
CMD ["--host", "127.0.0.1", "--port", "8765", "--data-dir", "/data", "--storage", "fernet"]
