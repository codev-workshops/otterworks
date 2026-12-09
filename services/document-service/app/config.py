"""Application configuration via pydantic-settings."""

from pydantic_settings import BaseSettings


class Settings(BaseSettings):
    app_name: str = "document-service"
    app_version: str = "0.1.0"
    debug: bool = False

    database_url: str = (
        "postgresql+asyncpg://otterworks:otterworks_dev@localhost:5432/otterworks"
    )
    db_pool_size: int = 10
    db_max_overflow: int = 20

    sns_topic_arn: str = ""
    aws_endpoint_url: str = ""
    aws_region: str = "us-east-1"
    sns_enabled: bool = False

    otel_exporter_otlp_endpoint: str = "http://localhost:4318"
    otel_enabled: bool = False

    request_log_dir: str = "/var/log/otterworks/document-service"
    request_log_max_bytes: int = 4 * 1024 * 1024
    request_log_backups: int = 2

    sentry_dsn: str = ""
    sentry_environment: str = "development"
    sentry_sample_rate: float = 1.0
    sentry_traces_sample_rate: float = 0.0

    rollup_enabled: bool = True
    rollup_interval_seconds: int = 60

    cors_origins: list[str] = ["http://localhost:3000", "http://localhost:4200"]

    model_config = {"env_prefix": "DOC_SVC_", "env_file": ".env", "extra": "ignore"}


settings = Settings()
