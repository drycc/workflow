FROM 127.0.0.1:5555/e2eapp/e2eapp:base
COPY index.html /app/index.html
WORKDIR /app
EXPOSE 5000
CMD ["httpd", "-f", "-p", "5000", "-h", "/app"]
