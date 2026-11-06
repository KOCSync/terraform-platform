FROM postgres:18-alpine

# curl: gọi Kubernetes API để lưu/đọc Secret password
RUN apk add --no-cache curl
COPY --from=mikefarah/yq:4 /usr/bin/yq /usr/bin/yq
COPY postgres/databases.yaml /config/databases.yaml
COPY --chmod=755 postgres/create-databases.sh /usr/local/bin/create-databases

USER postgres
ENTRYPOINT ["create-databases"]
