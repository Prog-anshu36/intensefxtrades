FROM python:3.13-slim
WORKDIR /app
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
COPY requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt
COPY dataset-package ./dataset-package
COPY dataset-package-us100 ./dataset-package-us100
COPY scripts/dataset_package.py ./scripts/dataset_package.py
COPY backend/xauusd_data_provider.py ./backend/xauusd_data_provider.py
RUN python scripts/dataset_package.py restore
RUN python scripts/dataset_package.py restore --target dataset-package-us100 --destination US100_Data
RUN python -c "from backend.xauusd_data_provider import LocalUS100DataProvider,LocalXAUUSDDataProvider; LocalXAUUSDDataProvider(cache_dir='/app/prebuilt-cache').ensure_index(); LocalUS100DataProvider(cache_dir='/app/prebuilt-cache').ensure_index()"
COPY . .
ENV PORT=5050
EXPOSE 5050
CMD ["python", "scripts/start_hosted.py"]
