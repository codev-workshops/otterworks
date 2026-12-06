FROM gradle:8.6-jdk17 AS builder

# Resolve Maven Central through a mirror: anonymous repo.maven.apache.org pulls get
# rate-limited (HTTP 429) on shared build hosts. Build with --build-arg MAVEN_MIRROR= to disable.
ARG MAVEN_MIRROR=https://maven-central.storage-download.googleapis.com/maven2/
COPY <<'EOF' /opt/gradle/init.d/maven-mirror.gradle
def mirror = System.getenv('MAVEN_MIRROR')
if (mirror) {
    def redirect = { repos ->
        repos.withType(MavenArtifactRepository).configureEach { repo ->
            if (repo.url.toString().startsWith('https://repo.maven.apache.org/maven2')) {
                repo.url = mirror
            }
        }
    }
    beforeSettings { settings ->
        settings.pluginManagement.repositories {
            maven { url mirror }
            gradlePluginPortal()
        }
        redirect(settings.dependencyResolutionManagement.repositories)
    }
    allprojects {
        redirect(buildscript.repositories)
        redirect(repositories)
    }
}
EOF

WORKDIR /app
COPY build.gradle settings.gradle ./
COPY gradle ./gradle
RUN gradle dependencies --no-daemon || true

COPY src ./src
RUN gradle bootJar --no-daemon

FROM eclipse-temurin:17-jre-jammy
RUN apt-get update && apt-get install -y --no-install-recommends curl && rm -rf /var/lib/apt/lists/*
WORKDIR /app
COPY --from=builder /app/build/libs/*.jar app.jar

RUN useradd -r -u 1001 appuser
USER appuser

EXPOSE 8081
HEALTHCHECK --interval=15s --timeout=5s CMD curl -f http://localhost:8081/health || exit 1
ENTRYPOINT ["java", "-jar", "app.jar"]
