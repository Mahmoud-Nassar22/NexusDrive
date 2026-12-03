def SERVICES = [
    'file-service': 'services/file-service/Dockerfile',
    'chat-service': 'services/chat-service/Dockerfile',
    'user-service': 'services/user-service/Dockerfile',
    'web'         : 'apps/web/Dockerfile',
]
def inNode(Closure body) {
    docker.image('node:22-alpine').inside('-e HOME=/tmp -e npm_config_cache=/tmp/.npm -e CI=true') {
        body()
    }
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
    }

}
