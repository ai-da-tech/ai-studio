# syntax=docker/dockerfile:1
# Temurin's JDK 25, Maven, and Eclipse JDT LS with java-debug where AI Studio starts them from (JDTLS.version,
# JDTLS.debugVersion), and Gradle for projects without a wrapper, each checked against its SHA-256.
FROM eclipse-temurin:25-jdk AS jdk

FROM eclipse-temurin:25-jdk AS gradle
ADD --checksum=sha256:4f2135b741f272acc88c168a52202a0a63fceee0cd61ee753da79694cd2b1e4b \
    https://services.gradle.org/distributions/gradle-9.9.3-bin.zip /tmp/gradle.zip
RUN mkdir -p /out && cd /out && jar xf /tmp/gradle.zip && mv gradle-9.9.3 gradle && chmod +x gradle/bin/gradle && chmod -R a+rX /out \
    && mkdir -p /out/bin && ln -s /usr/local/lib/gradle/bin/gradle /out/bin/gradle

FROM debian:trixie-slim AS build
ADD --checksum=sha256:b1f2abe0b3cccb462cf64fb4a5587c7d09df60cf8be7748b152cbd89d018bdc4 \
    https://download.eclipse.org/jdtls/milestones/1.63.0/jdt-language-server-1.63.0-202610191322.tar.gz /tmp/jdtls.tar.gz
ADD --checksum=sha256:4f4778d452a6a0665536f43ce4e32403a24be6593336b80dc85a322912859e24 \
    https://repo1.maven.org/maven2/com/microsoft/java/com.microsoft.java.debug.plugin/0.53.1/com.microsoft.java.debug.plugin-0.53.1.jar \
    /out/ai-studio/com.microsoft.java.debug.plugin-0.53.1.jar
ADD --checksum=sha256:80ffca22aed9e8b9713a232f3394fd81d7f20322df75efdb2b047dbd3e3a23bb \
    https://repo1.maven.org/maven2/org/apache/maven/apache-maven/3.9.16/apache-maven-3.9.16-bin.tar.gz /tmp/maven.tar.gz
RUN mkdir -p /out/ai-studio/jdtls-1.63.0 /out/maven \
    && tar -xzf /tmp/jdtls.tar.gz -C /out/ai-studio/jdtls-1.63.0 \
    && tar -xzf /tmp/maven.tar.gz -C /out/maven --strip-components=1 \
    && chmod -R a+rX /out

FROM scratch
COPY --from=jdk /opt/java/openjdk /usr/local/lib/jvm/temurin-25
COPY --from=build /out/ai-studio/ /usr/local/lib/ai-studio/
COPY --from=build /out/maven /usr/local/lib/maven
COPY --from=gradle /out/gradle /usr/local/lib/gradle
# A link, so that JDT LS finds Gradle's home from it.
COPY --from=gradle /out/bin/ /usr/local/bin/
COPY --chmod=755 <<'SCRIPT' /usr/local/bin/java
#!/bin/sh
exec /usr/local/lib/jvm/temurin-25/bin/java "$@"
SCRIPT
COPY --chmod=755 <<'SCRIPT' /usr/local/bin/javac
#!/bin/sh
exec /usr/local/lib/jvm/temurin-25/bin/javac "$@"
SCRIPT
COPY --chmod=755 <<'SCRIPT' /usr/local/bin/mvn
#!/bin/sh
exec /usr/local/lib/maven/bin/mvn "$@"
SCRIPT
ENV JAVA_HOME=/usr/local/lib/jvm/temurin-25
