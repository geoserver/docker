#!/bin/bash
echo "Welcome to GeoServer $GEOSERVER_VERSION"

# Filter that strips the PostgreSQL JNDI <Resource> block from stdin unless
# POSTGRES_JNDI_ENABLED is "true". The block is wrapped in
# <!-- POSTGRES_JNDI_RESOURCE_BEGIN --> ... <!-- POSTGRES_JNDI_RESOURCE_END -->
# markers in the default server.xml / server-https.xml templates. Applying the
# filter before envsubst ensures that credentials (e.g. POSTGRES_PASSWORD)
# are never substituted into the rendered file when JNDI is disabled.
function maybe_strip_jndi_resource() {
  if [ "${POSTGRES_JNDI_ENABLED}" = "true" ]; then
    cat
  else
    sed '/POSTGRES_JNDI_RESOURCE_BEGIN/,/POSTGRES_JNDI_RESOURCE_END/d'
  fi
}

# function that can be used to copy a custom config file to the catalina conf dir
function copy_custom_config() {
  CONFIG_FILE=$1
  # Use a custom "${CONFIG_FILE}" if the user mounted one into the container
  if [ -d "${CONFIG_OVERRIDES_DIR}" ] && [ -f "${CONFIG_OVERRIDES_DIR}/${CONFIG_FILE}" ]; then
    echo "Installing configuration override for ${CONFIG_FILE} with substituted environment variables"
    maybe_strip_jndi_resource < "${CONFIG_OVERRIDES_DIR}"/"${CONFIG_FILE}" | envsubst > "${CATALINA_HOME}/conf/${CONFIG_FILE}"
  elif [ -f "${CONFIG_DIR}/${CONFIG_FILE}" ]; then
    # Otherwise use the default if it exists
    echo "Installing default ${CONFIG_FILE} with substituted environment variables"
    maybe_strip_jndi_resource < "${CONFIG_DIR}"/"${CONFIG_FILE}" | envsubst > "${CATALINA_HOME}/conf/${CONFIG_FILE}"

    # since autodeploy is disabled by default, we need to enable it if the user has not provided a custom server.xml
    if [ "${CONFIG_FILE}" = "server.xml" ] && [ "${ROOT_WEBAPP_REDIRECT}" = "true" ] && [ "${WEBAPP_CONTEXT}" != "" ]; then
        echo "Deploying ROOT context to allow for redirect to ${WEBAPP_CONTEXT}"
        sed -i '\:</Host>:i\<Context override="true" docBase="ROOT" path=""></Context>' $CATALINA_HOME/conf/server.xml
    fi
  fi
}

## Add a permanent redirect (HTTP 301) from the root webapp ("/") to geoserver web interface ("/geoserver/web")
if [ "${ROOT_WEBAPP_REDIRECT}" = "true" ] && [ "${WEBAPP_CONTEXT}" != "" ]; then
  if [ ! -d $CATALINA_HOME/webapps/ROOT ]; then
      mkdir $CATALINA_HOME/webapps/ROOT
  fi

  cat > $CATALINA_HOME/webapps/ROOT/index.jsp << EOF
<%
  final String redirectURL = "/${WEBAPP_CONTEXT}/web/";
  response.setStatus(HttpServletResponse.SC_MOVED_PERMANENTLY);
  response.setHeader("Location", redirectURL);
%>
EOF
fi

# Set the HEALTHCHECK URL depending on the webapp context
# remove duplicate forward slashes
DEFAULT_HEALTHCHECK_URL=$(echo "localhost:8080/${WEBAPP_CONTEXT}/web/wicket/resource/org.geoserver.web.GeoServerBasePage/img/logo.png" | tr -s /)
DEFAULT_HEALTHCHECK_URL="http://${DEFAULT_HEALTHCHECK_URL}"
# write the healthcheck URL to a file that geoserver user has access to but is not served by tomcat
echo "${HEALTHCHECK_URL:-$DEFAULT_HEALTHCHECK_URL}" > $CATALINA_HOME/conf/healthcheck_url.txt

# ensure that GEOSERVER_DATA_DIR exists as a directory
if [ ! -e "$GEOSERVER_DATA_DIR" ]; then
  mkdir -p $GEOSERVER_DATA_DIR
  echo "Created new GeoServer data directory $GEOSERVER_DATA_DIR as it did not exist."
fi

if [ "${SKIP_DEMO_DATA}" = "true" ]; then
  # skipping demo data

  if [ "$SET_GEOSERVER_REQUIRE_FILE" = true ]; then
    echo "SET_GEOSERVER_REQUIRE_FILE will be ignored because SKIP_DEMO_DATA is set to true"
  fi

  # unset geoserver require file
  if [ ! -z "$GEOSERVER_REQUIRE_FILE" ]; then
    echo "GEOSERVER_REQUIRE_FILE will be ignored because SKIP_DEMO_DATA is set to true"
    unset GEOSERVER_REQUIRE_FILE
  fi
else
  # using demo data if data dir does not contain geoserver require file

  # set geoserver require file to the correct value
  if [ "$SET_GEOSERVER_REQUIRE_FILE" = true ]; then
    if [ -z "$GEOSERVER_REQUIRE_FILE" ]; then
      export GEOSERVER_REQUIRE_FILE="$GEOSERVER_DATA_DIR/global.xml"
    else
      echo "SET_GEOSERVER_REQUIRE_FILE is ignored because GEOSERVER_REQUIRE_FILE is set to a value"
    fi
  fi

  ## install release data directory if needed before starting tomcat
  if [ ! -f "$GEOSERVER_REQUIRE_FILE" ]; then
    echo "Initialize $GEOSERVER_DATA_DIR from data directory included in geoserver.war"
    cp -r $CATALINA_HOME/webapps/geoserver/data/* $GEOSERVER_DATA_DIR
  fi
fi

## install GeoServer extensions before starting the tomcat
/opt/install-extensions.sh

# copy additional geoserver libs before starting the tomcat
# we also count whether at least one file with the extensions exists
count=`ls -1 $ADDITIONAL_LIBS_DIR/*.jar 2>/dev/null | wc -l`
if [ -d "$ADDITIONAL_LIBS_DIR" ] && [ $count != 0 ]; then
    cp $ADDITIONAL_LIBS_DIR/*.jar $CATALINA_HOME/webapps/geoserver/WEB-INF/lib/
    echo "Installed $count JAR extension file(s) from the additional libs folder"
fi

# copy additional fonts before starting the tomcat
# we also count whether at least one file with the fonts exists
ttf_count=$(ls -1 "$ADDITIONAL_FONTS_DIR"/*.ttf 2>/dev/null | wc -l)
ttc_count=$(ls -1 "$ADDITIONAL_FONTS_DIR"/*.ttc 2>/dev/null | wc -l)
total_count=$((ttf_count + ttc_count))
if [ -d "$ADDITIONAL_FONTS_DIR" ] && [ $total_count != 0 ]; then
    [ "$ttf_count" -gt 0 ] && cp "$ADDITIONAL_FONTS_DIR"/*.ttf /usr/share/fonts/truetype/
    [ "$ttc_count" -gt 0 ] && cp "$ADDITIONAL_FONTS_DIR"/*.ttc /usr/share/fonts/truetype/

    echo "Installed $total_count ttf/ttc font file(s) from the additional fonts folder"
fi

# if JSONP_ENABLED enabled, this will add the the context param to the end of the web.xml
# (this will only happen if the context param has not yet been added before)
if [ "${JSONP_ENABLED}" = "true" ]; then
  if ! grep -q JsonpEnabledByStartupScript "$CATALINA_HOME/webapps/geoserver/WEB-INF/web.xml"; then
    echo "Enable JSONP for $CATALINA_HOME/webapps/geoserver/WEB-INF/web.xml"

    sed -i "\:</web-app>:i\\
    <!-- JsonpEnabledByStartupScript -->\n\
    <context-param>\n\
      <param-name>ENABLE_JSONP</param-name>\n\
      <param-value>true</param-value>\n\
    </context-param>\n" "$CATALINA_HOME/webapps/geoserver/WEB-INF/web.xml";
  fi
fi

# configure CORS (inspired by https://github.com/oscarfonts/docker-geoserver)
# if enabled, this will add the filter definition and filter-mapping to web.xml
# The filter-mapping is inserted BEFORE the Spring Security filterChainProxy
# so that CORS preflight (OPTIONS) requests are handled before authentication.
# (this will only happen if our filter has not yet been added before)
if [ "${CORS_ENABLED}" = "true" ]; then
  if ! grep -q DockerGeoServerCorsFilter "$CATALINA_HOME/webapps/geoserver/WEB-INF/web.xml"; then
    echo "Enable CORS for $CATALINA_HOME/webapps/geoserver/WEB-INF/web.xml"

    # Add support for access-control-allow-credentials when the origin is not a wildcard when specified via env var
    if [ "${CORS_ALLOWED_ORIGINS}" != "*" ] && [ "${CORS_ALLOW_CREDENTIALS}" = "true" ]; then
      CORS_ALLOW_CREDENTIALS="true"
    else
      CORS_ALLOW_CREDENTIALS="false"
    fi

    # Add the filter definition before </web-app>
    sed -i "\:</web-app>:i\\
    <filter>\n\
      <filter-name>DockerGeoServerCorsFilter</filter-name>\n\
      <filter-class>org.apache.catalina.filters.CorsFilter</filter-class>\n\
      <init-param>\n\
          <param-name>cors.allowed.origins</param-name>\n\
          <param-value>${CORS_ALLOWED_ORIGINS}</param-value>\n\
      </init-param>\n\
      <init-param>\n\
          <param-name>cors.allowed.methods</param-name>\n\
          <param-value>${CORS_ALLOWED_METHODS}</param-value>\n\
      </init-param>\n\
      <init-param>\n\
        <param-name>cors.allowed.headers</param-name>\n\
        <param-value>${CORS_ALLOWED_HEADERS}</param-value>\n\
      </init-param>\n\
      <init-param>\n\
        <param-name>cors.support.credentials</param-name>\n\
        <param-value>${CORS_ALLOW_CREDENTIALS}</param-value>\n\
      </init-param>\n\
    </filter>" "$CATALINA_HOME/webapps/geoserver/WEB-INF/web.xml";

    # Add the filter-mapping BEFORE filterChainProxy so CORS preflight
    # requests are handled before Spring Security rejects them with 401/403.
    # filterChainProxy appears twice in web.xml: in the <filter> definition and
    # in the <filter-mapping>. We skip the first occurrence and insert before
    # the second (which is the filter-mapping we need to precede).
    WEBXML="$CATALINA_HOME/webapps/geoserver/WEB-INF/web.xml"
    # Find the line number of the second occurrence of filterChainProxy
    LINE=$(grep -n "filterChainProxy" "$WEBXML" | sed -n '2p' | cut -d: -f1)
    # Insert the CORS filter-mapping 1 line before (the <filter-mapping> tag is on the previous line)
    if [ -n "$LINE" ]; then
      INSERT_LINE=$((LINE - 1))
      sed -i "${INSERT_LINE}i\\    <filter-mapping>\n      <filter-name>DockerGeoServerCorsFilter</filter-name>\n      <url-pattern>/*</url-pattern>\n    </filter-mapping>" "$WEBXML"
    fi
  fi
fi

# Use a custom "context.xml" if the user mounted one into the container (there is no default)
copy_custom_config "context.xml"

# Use a custom "server.xml" if the user mounted one into the container
copy_custom_config "server.xml"

# Use a custom "web.xml" if the user mounted one into the container
if [ -d "${CONFIG_OVERRIDES_DIR}" ] && [ -f "${CONFIG_OVERRIDES_DIR}/web.xml" ]; then
  echo "Installing configuration override for web.xml with substituted environment variables"

  if [ "${JSONP_ENABLED}" = "true" ]; then
    echo "Warning: the JSONP_ENABLED's changes will be overwritten!"
  fi

  if [ "${CORS_ENABLED}" = "true" ]; then
    echo "Warning: the CORS_ENABLED's changes will be overwritten!"
  fi

  envsubst < "${CONFIG_OVERRIDES_DIR}"/web.xml > "${CATALINA_HOME}/webapps/geoserver/WEB-INF/web.xml"
fi

if [ "${HTTPS_ENABLED}" = "true" ]; then
  if [ ! -f "${HTTPS_KEYSTORE_FILE}" ]; then
    echo "ERROR: HTTPS was enabled but keystore file was not mounted to container [${HTTPS_KEYSTORE_FILE}]"
    exit 1
  fi
  echo "Installing [${CATALINA_HOME}/conf/server.xml] with HTTPS support using substituted environment variables"
  maybe_strip_jndi_resource < "${CONFIG_DIR}"/server-https.xml | envsubst > "${CATALINA_HOME}/conf/server.xml"
fi

# start the tomcat
# CIS - Tomcat Benchmark recommendations:
# * Turn off session facade recycling
# * Set a nondeterministic Shutdown command value
if [ ! "${ENABLE_DEFAULT_SHUTDOWN}" = "true" ]; then
  REPLACEMENT="$(echo $RANDOM | md5sum | head -c 10)"
  sed -i 's/SHUTDOWN/'"$REPLACEMENT"'/g' "$CATALINA_HOME/conf/server.xml"
  REPLACEMENT=
fi

# Handle GeoServer admin credentials
/opt/handle_geoserver_admin_credentials.sh

# Run as non-privileged user
if [ "${RUN_UNPRIVILEGED}" = "true" ]
then
  echo "The server will be run as non-privileged user"

  RUN_WITH_USER_UID=${RUN_WITH_USER_UID:=999}
  RUN_WITH_USER_GID=${RUN_WITH_USER_GID:=${RUN_WITH_USER_UID}}

  echo "Setting up user with UID/GID (${RUN_WITH_USER_UID}:${RUN_WITH_USER_GID})"

  # Handle group setup
  if getent group ${RUN_WITH_USER_GID} >/dev/null 2>&1; then
    GROUP_NAME=$(getent group ${RUN_WITH_USER_GID} | cut -d: -f1)
    echo "Using existing group: ${GROUP_NAME} (${RUN_WITH_USER_GID})"
  else
    GROUP_NAME="tomcat"
    addgroup --gid ${RUN_WITH_USER_GID} ${GROUP_NAME}
    echo "Created new group: ${GROUP_NAME} (${RUN_WITH_USER_GID})"
  fi

  # Handle user setup - use existing user if available
  if getent passwd ${RUN_WITH_USER_UID} >/dev/null 2>&1; then
    USER_NAME=$(getent passwd ${RUN_WITH_USER_UID} | cut -d: -f1)
    echo "Using existing user: ${USER_NAME} (${RUN_WITH_USER_UID})"

    # Ensure user is in the correct group
    usermod -g ${RUN_WITH_USER_GID} ${USER_NAME} 2>/dev/null || {
      echo "Warning: Could not change primary group for user ${USER_NAME}"
    }
  else
    USER_NAME="tomcat"
    adduser --system -u ${RUN_WITH_USER_UID} --gid ${RUN_WITH_USER_GID} \
            --no-create-home ${USER_NAME}
    echo "Created user: ${USER_NAME} (${RUN_WITH_USER_UID}:${RUN_WITH_USER_GID})"
  fi

  if [ -n "$CHANGE_OWNERSHIP_ON_FOLDERS" ]; then
    echo "Changing ownership to ${USER_NAME}:${GROUP_NAME} for: $CHANGE_OWNERSHIP_ON_FOLDERS"
    chown -R ${USER_NAME}:${GROUP_NAME} $CHANGE_OWNERSHIP_ON_FOLDERS
  fi

  echo "Starting GeoServer as user: ${USER_NAME} (${RUN_WITH_USER_UID}:${RUN_WITH_USER_GID})"
  exec setpriv --reuid $RUN_WITH_USER_UID --regid $RUN_WITH_USER_GID --init-groups \
    $CATALINA_HOME/bin/catalina.sh run -Dorg.apache.catalina.connector.RECYCLE_FACADES=true
else
  exec $CATALINA_HOME/bin/catalina.sh run -Dorg.apache.catalina.connector.RECYCLE_FACADES=true
fi
