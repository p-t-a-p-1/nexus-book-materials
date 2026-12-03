FROM python:3.13-slim
RUN python -m pip install --no-cache-dir 'psycopg[binary]==3.2.13'
WORKDIR /demo
COPY *.py ./
CMD ["python", "-u", "app.py"]
