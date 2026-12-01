FROM rabbitmq:4.3.8-management

# No delayed-message plugin: Kodus retries through TTL wait queues since
# kodus-ai #1663. The base image already ships rabbitmqadmin v2.
RUN rabbitmq-plugins enable --offline rabbitmq_management rabbitmq_prometheus

# Provide default configuration artifacts for local development.
COPY rabbitmq.conf /etc/rabbitmq/rabbitmq.conf
COPY init-definitions.sh /usr/local/bin/init-definitions.sh
RUN chmod +x /usr/local/bin/init-definitions.sh
