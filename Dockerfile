FROM debian

ARG DEBIAN_FRONTEND=noninteractive

RUN apt-get update && \
    apt-get install apt-utils -y && \
    apt-get upgrade -y && \
    apt-get install nginx -y && \
    apt-get install mariadb-server -y && \
    apt-get install redis-server -y && \
    apt-get install beanstalkd -y
RUN apt-get install php8.4-fpm -y && \
    apt-get install php8.4-pcov -y && \
    apt-get install php8.4-redis -y && \
    apt-get install php8.4-curl -y && \
    apt-get install php8.4-mysql -y && \
    apt-get install php8.4-mongodb -y && \
    apt-get install php8.4-xml -y && \
    apt-get install php8.4-mbstring -y && \
    apt-get install php8.4-yaml -y && \
    apt-get install php8.4-dev -y && \
    apt-get install php8.4-zip -y && \
    apt-get install php8.4-gd -y
RUN apt-get install phpunit -y && \
    apt-get install inotify-tools -y && \
    apt-get install wget -y && \
    apt-get install gnupg -y && \
    apt-get install zip -y && \
    apt-get install git -y && \
    apt-get install composer -y && \
    apt-get install vim -y && \
    apt-get install tmux -y && \
    apt-get install supervisor -y
RUN apt-get install python3-pip -y && \
    apt-get install curl -y
# 前端测试的事中观测：Xvfb 承载有头 Chromium，x11vnc + noVNC 提供只读画面
RUN apt-get install xvfb -y && \
    apt-get install x11vnc -y && \
    apt-get install novnc -y && \
    apt-get install websockify -y

# kafka 队列：可选组件——这里只装，默认不启动，启动命令加 --enable kafka 才起 broker。
# 三样东西：php-rdkafka 扩展（php-vibe-coding-frame 的 kafka 队列实现用的客户端，装了不影响不用它的项目）、
# broker 本体（官方 tar 包，KRaft 单机模式、不需要 zookeeper）与看消息用的 kcat；jre 是 broker 的运行环境，
# procps 是 kafka-server-stop.sh 找进程要用的。pecl 与编译工具链由上面的 php8.4-dev 带出来
ARG KAFKA_VERSION=4.1.2
ARG KAFKA_SCALA_VERSION=2.13
ARG RDKAFKA_VERSION=6.0.5
# pecl 的 REST 元数据接口在部分网络下不可用（报 Package rdkafka does not have REST info xml available），
# 直接下载固定版本的 tarball 安装，绕过包元数据查询。
RUN apt-get install -y librdkafka-dev default-jre-headless kcat procps && \
    curl -fsSL "https://pecl.php.net/get/rdkafka-${RDKAFKA_VERSION}.tgz" -o /tmp/rdkafka.tgz && \
    pecl install /tmp/rdkafka.tgz && \
    rm -f /tmp/rdkafka.tgz && \
    echo "extension=rdkafka.so" > /etc/php/8.4/mods-available/rdkafka.ini && \
    phpenmod -v 8.4 rdkafka && \
    curl -fsSL "https://mirrors.aliyun.com/apache/kafka/${KAFKA_VERSION}/kafka_${KAFKA_SCALA_VERSION}-${KAFKA_VERSION}.tgz" -o /tmp/kafka.tgz && \
    tar xzf /tmp/kafka.tgz -C /opt && \
    mv "/opt/kafka_${KAFKA_SCALA_VERSION}-${KAFKA_VERSION}" /opt/kafka && \
    rm /tmp/kafka.tgz && \
    for cmd in kafka-topics kafka-consumer-groups kafka-console-producer kafka-console-consumer kafka-configs kafka-get-offsets; do \
        printf '#!/bin/sh\nexec /opt/kafka/bin/%s.sh "$@"\n' "$cmd" > "/usr/local/bin/${cmd}"; \
        chmod +x "/usr/local/bin/${cmd}"; \
    done

# 单机开发环境的 broker 覆盖项追加在出厂 server.properties 之后（不整份替换，避免跟不上版本变化）
COPY ./config/kafka_server.properties /opt/kafka/config/harness.properties
RUN cat /opt/kafka/config/harness.properties >> /opt/kafka/config/server.properties

# deb 里没有 kafka 包，init 脚本自己写（KRaft 首次启动前要格式化元数据，见脚本里的注释）
COPY ./config/kafka_init.sh /etc/init.d/kafka
RUN chmod +x /etc/init.d/kafka

# frp 客户端：容器启动后由项目自己的钩子用来把测试域名注册到测试机 frps（项目侧配置见各仓库的
# project/config/development/frp/，是否注册由项目决定，镜像只保证容器内命令可用）。
# 按构建架构选包（amd64 / arm64）——Apple Silicon 上构建出来的是 arm64 镜像。
# 构建时直连 github.com 不通的话，换成 api.github.com 的资产地址（与 otelcol 的安装说明同一套办法）
ARG FRP_VERSION=0.72.0
RUN case "$(dpkg --print-architecture)" in \
        amd64) frp_arch=amd64 ;; \
        arm64) frp_arch=arm64 ;; \
        *) echo "unsupported arch: $(dpkg --print-architecture)" >&2; exit 1 ;; \
    esac && \
    curl -fsSL "https://github.com/fatedier/frp/releases/download/v${FRP_VERSION}/frp_${FRP_VERSION}_linux_${frp_arch}.tar.gz" -o /tmp/frp.tar.gz && \
    tar xzf /tmp/frp.tar.gz -C /tmp && \
    install /tmp/frp_${FRP_VERSION}_linux_${frp_arch}/frpc /usr/local/bin/frpc && \
    rm -rf /tmp/frp.tar.gz /tmp/frp_${FRP_VERSION}_linux_${frp_arch}

RUN curl -fsSL https://deb.nodesource.com/setup_20.x | bash -
RUN apt install -y nodejs

RUN npm install -g @anthropic-ai/claude-code@v2.1.217

# Orca Server：无头 runtime，容器启动后由它托管 Claude 与各个终端标签页。
# 安装包自带 Node 运行时；按构建架构选择 x64 / arm64 资产并校验 sha256。
ARG ORCA_VERSION=1.4.311
RUN case "$(dpkg --print-architecture)" in \
        amd64) orca_arch=x64 ;; \
        arm64) orca_arch=arm64 ;; \
        *) echo "unsupported arch: $(dpkg --print-architecture)" >&2; exit 1 ;; \
    esac && \
    mkdir -p /tmp/orca-server-download && \
    cd /tmp/orca-server-download && \
    curl -fsSL "https://github.com/stablyai/orca/releases/download/v${ORCA_VERSION}/orca-server-linux-${orca_arch}.tar.gz" -o "orca-server-linux-${orca_arch}.tar.gz" && \
    curl -fsSL "https://github.com/stablyai/orca/releases/download/v${ORCA_VERSION}/orca-server-sha256sums.txt" -o orca-server-sha256sums.txt && \
    sha256sum --check --ignore-missing orca-server-sha256sums.txt && \
    mkdir -p /opt/orca-server && \
    tar -xzf "orca-server-linux-${orca_arch}.tar.gz" -C /opt/orca-server --strip-components=1 && \
    rm -rf /tmp/orca-server-download && \
    ln -sf /opt/orca-server/bin/orca-ide /usr/local/bin/orca-ide

# Playwright 前端测试栈：容器内 Chromium + trace/录像/截图 + V8 覆盖率。
# 浏览器随镜像安装，测试不依赖宿主机 Chrome；观测入口由 nginx 8080 提供。
COPY ./coverage/playwright/ /usr/local/share/harness/playwright/
RUN cd /usr/local/share/harness/playwright && \
    npm ci --no-audit --no-fund && \
    npx playwright install --with-deps chromium && \
    chmod +x live-view.sh

COPY ./shell/start.sh /bin/start
RUN chown root:root /bin/start && \
    chmod +x /bin/start

# PHP 覆盖率工具（黑盒 / 单测）：采集器 + 汇总/重置命令。
# 采集器由 start.sh 写入 PHP 的 auto_prepend_file，覆盖 FPM、CLI 与队列 worker。
RUN mkdir -p /usr/local/lib/harness/coverage /usr/local/share/harness/coverage/reports /var/log/harness-coverage/playwright/runs /var/log/harness-coverage/php-report /var/log/harness-coverage/rounds && \
    chmod 0777 /var/log/harness-coverage /var/log/harness-coverage/playwright /var/log/harness-coverage/playwright/runs /var/log/harness-coverage/php-report /var/log/harness-coverage/rounds
COPY ./shell/coverage_prepend.php ./shell/coverage_report.php /usr/local/lib/harness/coverage/
COPY --chmod=755 ./shell/coverage-report ./shell/coverage-reset ./shell/frontend-coverage-report \
     ./shell/playwright-run ./shell/round-report ./shell/round-status ./shell/coverage-trend \
     /usr/local/bin/

# 覆盖率指南、轮次注册、实时状态、趋势分析与全量报告
COPY ./coverage/README.md ./coverage/round-report.md \
     ./coverage/round-state.js ./coverage/round-status.js ./coverage/coverage-trend.js ./coverage/round-report.js \
     ./coverage/case-design.js ./coverage/checkpoints.js \
     /usr/local/share/harness/coverage/

# 通用综合测试平台骨架：目录结构、单轮编排与通用破坏性工具。
# 具体项目的测试用例、造数脚本与报告不随镜像发布，运行时放入 /var/www/test_usecase。
COPY ./test_usecase/ /var/www/test_usecase/
RUN chmod +x /var/www/test_usecase/run-all.sh && \
    mkdir -p /usr/local/share/harness/test_usecase && \
    cp /var/www/test_usecase/TEST_DESIGN.md /usr/local/share/harness/test_usecase/TEST_DESIGN.md
COPY ./config/coverage_reports.html /usr/local/share/harness/coverage/reports/index.html
COPY ./config/playwright_index.html /usr/local/share/harness/coverage/index.html

COPY ./config/bashrc /root/.bashrc
COPY ./config/append_system_prompt.md /root/.append_system_prompt.md
COPY ./config/tmux.conf /root/.tmux.conf

# Orca Server 守护入口、Claude 启动配置写入脚本与工作区初始化脚本
COPY --chmod=755 ./shell/orca-serve-entry /usr/local/bin/orca-serve-entry
RUN mkdir -p /usr/local/lib/harness/orca
COPY --chmod=755 ./shell/orca_prepare_profile.py /usr/local/lib/harness/orca/orca_prepare_profile.py
COPY --chmod=755 ./shell/orca_start.sh /usr/local/lib/harness/orca/orca_start.sh

RUN git clone https://github.com/smarty-kiki/chrome_do_action.git /var/www/chrome_do_action
RUN cd /var/www/chrome_do_action/server && npm install && npm run build
RUN cd /var/www/chrome_do_action/cli && npm install && npm run build && npm link

# chrome_call_your_claude_code 的打字/抓屏后端补上 Orca 终端（--orca-terminal <handle>）
COPY ./shell/patch_chrome_call.py /tmp/patch_chrome_call.py
RUN git clone https://github.com/smarty-kiki/chrome_call_your_claude_code /var/www/chrome_call_your_claude_code
RUN python3 /tmp/patch_chrome_call.py /var/www/chrome_call_your_claude_code/server && rm /tmp/patch_chrome_call.py
RUN cd /var/www/chrome_call_your_claude_code/server && npm install

COPY ./config/nginx_harness.conf /etc/nginx/conf.d/harness.conf
COPY ./config/nginx_playwright.conf /etc/nginx/conf.d/harness_playwright.conf
COPY ./config/supervisor_playwright.conf /etc/supervisor/conf.d/playwright.conf
COPY ./config/supervisor_orca.conf /etc/supervisor/conf.d/orca_server.conf
COPY ./config/mariadb_harness.cnf /etc/mysql/mariadb.conf.d/99-harness.cnf
COPY ./config/redis_harness.conf /tmp/redis_harness.conf

COPY ./shell/config_init.sh /tmp/config_init.sh
RUN /bin/bash /tmp/config_init.sh

ENV LC_ALL C.UTF-8

EXPOSE 80 3306 6768 8080 9092 12345 12346

CMD start
