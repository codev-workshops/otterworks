# LEGACY: Java 11 (target: Java 17+). Maven build, matching the legacy Java enterprise pattern.
# NOTE: legacy-portal deploys to a VM / on-prem host today (see docker-compose.onprem.yml,
# scripts/run-onprem.sh, deploy/legacy-portal.service). It is intentionally NOT on the Helm/EKS
# deploy path — it is the rehost / decomposition "before" state.
FROM maven:3.9-eclipse-temurin-11 AS builder

# Resolve Maven Central through a mirror: anonymous repo.maven.apache.org pulls get
# rate-limited (HTTP 429) on shared build hosts. Build with --build-arg MAVEN_MIRROR= to disable.
ARG MAVEN_MIRROR=https://maven-central.storage-download.googleapis.com/maven2/
RUN if [ -n "$MAVEN_MIRROR" ]; then mkdir -p /root/.m2 && printf '%s\n' \
      '<settings><mirrors><mirror>' \
      '<id>central-mirror</id><mirrorOf>central</mirrorOf>' \
      "<url>$MAVEN_MIRROR</url>" \
      '</mirror></mirrors></settings>' > /root/.m2/settings.xml; fi

WORKDIR /app
COPY pom.xml .
# Download dependencies first for Docker layer caching.
RUN mvn -B dependency:go-offline

COPY src/ src/
RUN mvn -B package -DskipTests

# LEGACY: JRE 11 runtime (target: eclipse-temurin:17-jre or 21-jre).
FROM eclipse-temurin:11-jre-jammy

RUN apt-get update && apt-get install -y --no-install-recommends curl && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY --from=builder /app/target/legacy-portal.jar app.jar

RUN useradd -r -u 1001 appuser
USER appuser

EXPOSE 8095
HEALTHCHECK --interval=30s --timeout=5s --start-period=40s --retries=3 \
    CMD curl -f http://localhost:8095/health || exit 1

ENTRYPOINT ["java", "-jar", "app.jar"]
