FROM busybox:1.36
COPY version /www/index.html
CMD ["httpd", "-f", "-p", "8080", "-h", "/www"]
