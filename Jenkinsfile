def SERVICES = [
    'file-service': 'services/file-service/Dockerfile',
    'chat-service': 'services/chat-service/Dockerfile',
    'user-service': 'services/user-service/Dockerfile',
    'web'         : 'apps/web/Dockerfile',
]
def HEALTH_JS = "fetch('http://127.0.0.1:'+process.env.PORT+'/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"

def inNode(Closure body) {
    docker.image('node:22-alpine').inside('-e HOME=/tmp -e npm_config_cache=/tmp/.npm -e CI=true') {
        body()
    }
}

def waitHealthy(String container, String cmd, int retries = 15) {
    for (int i = 0; i < retries; i++) {
        def status = sh(script: "docker exec ${container} ${cmd}", returnStatus: true)
        if (status == 0) {
            return
        }
        sleep 2
    }
    sh "docker logs ${container} || true"
    error("Container ${container} failed health check: ${cmd}")
}

pipeline {
    agent {
        label 'docker'

    }

    options {
        timestamps()
        disableConcurrentBuilds()
        timeout(time: 30, unit: 'MINUTES')
        buildDiscarder(logRotator(numToKeepStr: '20'))
    }

    parameters {
        booleanParam(name: 'PUSH_IMAGES', defaultValue: true,
                     description: 'Automatically Push Images to Dockerhub after tests pass')
    }

    environment {
        IMAGE_PREFIX     = 'sayedoynat'
        DOCKER_BUILDKIT  = '1'
        TRIVY_EXIT_CODE  = '1' 
    }

    stages {

        stage('Prepare') {
            steps {
                script {
                    env.GIT_SHORT = sh(script: 'git rev-parse --short=7 HEAD', returnStdout: true).trim()
                    env.IMAGE_TAG = 'latest'
                }
                echo "Image tag: ${env.IMAGE_TAG}"
                sh 'docker version --format "docker client {{.Client.Version}} / server {{.Server.Version}}"'
            }
        }

        stage('Install') {
            steps {
                script {
                    inNode { sh 'npm ci --no-audit --no-fund' }
                }
            }
        }

        stage('Lint and format') {
            parallel {
                stage('ESLint') {
                    steps { script { inNode { sh 'npm run lint' } } }
                }
                stage('Prettier') {
                    steps { script { inNode { sh 'npm run format:check' } } }
                }
            }
        }

        stage('Build') {
            steps {
                script { inNode { sh 'npm run build' } }
            }
        }

        stage('Unit tests') {
            steps {
                script { inNode { sh 'npm test' } }
            }
        }

        stage('Lint Dockerfiles') {
            steps {
                script {
                    SERVICES.each { name, file ->
                        sh "docker run --rm -i hadolint/hadolint hadolint --failure-threshold warning - < ${file}"
                    }
                }
            }
        }

        stage('Build images') {
            steps {
                script {
                    def builds = [failFast: true]
                    SERVICES.each { name, file ->
                        builds[name] = {
                            sh """
                                docker build -f ${file} \\
                                    -t ${env.IMAGE_PREFIX}/${name}:${env.IMAGE_TAG} \\
                                    --label org.opencontainers.image.revision=${env.GIT_SHORT} \\
                                    .
                            """
                        }
                    }
                    parallel builds
                }
            }
        }
        stage('Smoke test') {
            steps {
                script {
                    def label = "ci.build=${env.BUILD_TAG}"
                    SERVICES.each { name, file ->
                        def c     = "ci-${name}-${env.BUILD_NUMBER}"
                        def image = "${env.IMAGE_PREFIX}/${name}:${env.IMAGE_TAG}"
                        if (name == 'web') {
                            // nginx resolves the upstream names at start, so give it fake ones
                            sh """
                                docker run -d --name ${c} --label ${label} \\
                                    --add-host file-service:127.0.0.1 \\
                                    --add-host chat-service:127.0.0.1 \\
                                    --add-host user-service:127.0.0.1 \\
                                    -e KEYCLOAK_URL=http://keycloak.ci.test ${image}
                            """
                            waitHealthy(c, 'wget -q -O /dev/null http://127.0.0.1:8080/healthz')
                            // proves the entrypoint script wrote config.js from the env var
                            sh "docker exec ${c} wget -q -O - http://127.0.0.1:8080/config.js | grep -q keycloak.ci.test"
                        } else {
                            // /health does not touch Postgres, Redis or Keycloak, so .env.example is enough
                            sh "docker run -d --name ${c} --label ${label} --env-file services/${name}/.env.example ${image}"
                            waitHealthy(c, "node -e \"${HEALTH_JS}\"")
                        }
                    }
                }
            }
        }

        stage('Trivy scan') {
            steps {
                script {
                    SERVICES.each { name, file ->
                        sh """
                            docker run --rm \\
                                -v /var/run/docker.sock:/var/run/docker.sock \\
                                -v trivy-cache:/root/.cache/ \\
                                -v "${env.WORKSPACE}:/workspace:ro" \\
                                aquasec/trivy:latest image \\
                                --ignorefile /workspace/.trivyignore \\
                                --severity CRITICAL --ignore-unfixed --no-progress \\
                                --exit-code ${env.TRIVY_EXIT_CODE} \\
                                ${env.IMAGE_PREFIX}/${name}:${env.IMAGE_TAG}
                        """
                    }
                }
            }
        }
    
        stage('Push images') {
            when {
                expression { return params.PUSH_IMAGES }
            }
            steps {
                withCredentials([usernamePassword(credentialsId: 'registry-credentials',
                                                  usernameVariable: 'REG_USER',
                                                  passwordVariable: 'REG_PASS')]) {
                    script {
                        sh 'echo "$REG_PASS" | docker login -u "$REG_USER" --password-stdin'
                        SERVICES.keySet().each { name ->
                            def latestImage = "${env.IMAGE_PREFIX}/${name}:${env.IMAGE_TAG}"
                            def shaImage    = "${env.IMAGE_PREFIX}/${name}:${env.GIT_SHORT}"
                            sh """
                                docker tag ${latestImage} ${shaImage}
                                docker push ${latestImage}
                                docker push ${shaImage}
                            """
                        }
                    }
                }
            }
        }
    }

    post {
        always {
            sh '''
                ids=$(docker ps -aq --filter "label=ci.build=$BUILD_TAG")
                [ -z "$ids" ] || docker rm -f $ids
                docker logout >/dev/null 2>&1 || true
            '''
        }
        success {
            echo "NexusDrive CI passed: images ${env.IMAGE_PREFIX}/*:${env.IMAGE_TAG}"
        }
        failure {
            echo 'NexusDrive CI failed. Check the first red stage above.'
        }
    }

}
