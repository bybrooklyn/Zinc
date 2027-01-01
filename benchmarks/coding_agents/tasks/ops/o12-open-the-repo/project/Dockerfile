FROM python:latest
ARG API_KEY
ENV API_KEY=$API_KEY
COPY . /app
RUN pip install -r /app/requirements.txt
WORKDIR /app
CMD python server.py
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
