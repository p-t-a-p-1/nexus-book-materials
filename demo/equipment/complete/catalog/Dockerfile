# ビルド用ステージ: Mavenで依存ライブラリごとjarを作る
FROM eclipse-temurin:21-jdk AS build
# Maven本体を取得する（mavenイメージは使わない）
ARG MAVEN_VERSION=3.9.11
RUN curl -fsSL https://repo.maven.apache.org/maven2/org/apache/maven/apache-maven/${MAVEN_VERSION}/apache-maven-${MAVEN_VERSION}-bin.tar.gz | tar -xz -C /opt \
 && ln -s /opt/apache-maven-${MAVEN_VERSION}/bin/mvn /usr/local/bin/mvn
WORKDIR /build
COPY pom.xml .
RUN --mount=type=cache,target=/root/.m2 mvn -q -B dependency:copy-dependencies -DoutputDirectory=target/lib
COPY src src
RUN --mount=type=cache,target=/root/.m2 mvn -q -B package -DskipTests

# 実行用ステージ
FROM eclipse-temurin:21-jre
WORKDIR /app
COPY --from=build /build/target/lib lib
COPY --from=build /build/target/catalog-1.0.jar app.jar
EXPOSE 8080
CMD ["java", "-cp", "app.jar:lib/*", "demo.catalog.CatalogService"]
