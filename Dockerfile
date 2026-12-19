FROM python:3.13-slim
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1
WORKDIR /app
# uid 1000 is what Hugging Face Spaces runs containers as
RUN useradd --create-home --uid 1000 app
COPY requirements.txt .
RUN pip install -r requirements.txt
COPY churn_radar ./churn_radar
COPY app.py .
COPY .streamlit ./.streamlit
# Train at build time so the container starts instantly with a ready model, then run the
# evaluation quality gates: if the model regresses, the build (and so the deploy) fails
RUN python -m churn_radar.train && python -m churn_radar.evaluate --out reports && chown -R app /app
USER app
EXPOSE 8501
HEALTHCHECK --interval=30s --timeout=3s CMD python -c "import urllib.request; urllib.request.urlopen('http://localhost:8501/_stcore/health')"
CMD ["streamlit", "run", "app.py", "--server.address=0.0.0.0", "--server.port=8501"]
