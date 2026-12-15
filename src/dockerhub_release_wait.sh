#!/bin/bash

set -e


if [ -z "$TIME_TO_WAIT_RELEASE" ]; then
  TIME_TO_WAIT_RELEASE=240
fi

if [ -z "$TIME_TO_WAIT_START" ]; then
  TIME_TO_WAIT_START=30
fi

if [ -f /common_functions ]; then
    . /common_functions
elif [ -f ./common_functions ]; then
    . ./common_functions
fi


DOCKERHUB_REPO=$1
DOCKERHUB_NAME=$2

if [ -n "$3" ]; then
   echo "Received trigger parameter, will try to start build if not found"
   DOCKERHUB_TRIGGER=$3
fi


if [ -z "$DOCKERHUB_USER" ] ||  [ -z "$DOCKERHUB_PASS" ]; then
  echo "Did not receive correct arguments - need dockerhub user and password to check build history"
  exit 1
fi



if [ -z "$DOCKERHUB_REPO" ] ||  [ -z "$DOCKERHUB_NAME" ]; then
  echo "Did not receive correct arguments - docker image name and version"
  exit 1
fi

echo "Starting dockerhub release wait script"

check_result=$(curl -s -X GET -H "Content-Type: application/json" "https://hub.docker.com/v2/repositories/${DOCKERHUB_REPO}/tags/?page_size=100&name=${DOCKERHUB_NAME}" | grep "${DOCKERHUB_NAME}\"" | wc -l )

if [ $check_result -ne 0 ] && [[ -z "$GIT_COMMIT" ]]; then  
  echo "Found image already build in tags"
  exit 0
fi

# GitHub mode: GITHUB_STATUS_REPO (org/name) is the repository the image is built
# from. The image can come from the Docker Hub automated build or from the
# Jenkins build of the tag (Jenkinsfile that pushes), so instead of the Docker Hub
# build history this mode:
#  - succeeds as soon as the tag is on Docker Hub ("latest": pushed after the
#    start and reported successful by one of the two builds);
#  - fails at once when the builds that reported have all failed, with the link
#    to the failed build, instead of waiting for the timeout;
#  - fails when nothing at all reported in TIME_TO_WAIT_NO_RESULT minutes (default
#    90; Docker Hub reports only when its build ends), and when a finished Jenkins
#    build is not followed by the image or a Docker Hub result in
#    TIME_TO_WAIT_AFTER_JENKINS minutes (default 30);
#  - uses the trigger once, after TIME_TO_WAIT_START*10 seconds without any result.
# GITHUB_STATUS_REF is the git ref to read, default GIT_COMMIT, else the tag.
if [ -n "$GITHUB_STATUS_REPO" ]; then

  TIME_TO_WAIT_AFTER_JENKINS=${TIME_TO_WAIT_AFTER_JENKINS:-30}
  TIME_TO_WAIT_NO_RESULT=${TIME_TO_WAIT_NO_RESULT:-90}
  status_ref=${GITHUB_STATUS_REF:-${GIT_COMMIT:-$DOCKERHUB_NAME}}
  jenkins_job=$DOCKERHUB_NAME
  if [[ "$DOCKERHUB_NAME" == "latest" ]]; then
    jenkins_job=master
  fi

  start_epoch=$(date +%s)
  # statuses from a few minutes before the start: the tag is created just before
  since=$(date -u -d "@$(( start_epoch - 300 ))" +%Y-%m-%dT%H:%M:%SZ)
  start_deadline=$(( start_epoch + TIME_TO_WAIT_START * 10 ))
  no_result_deadline=$(( start_epoch + TIME_TO_WAIT_NO_RESULT * 60 ))
  release_deadline=$(( start_deadline + TIME_TO_WAIT_RELEASE * 60 ))
  jenkins_done_at=0
  triggered=""
  last_report=""

  echo "-------------------------------------------------------------------------------"
  echo "Wait for $DOCKERHUB_REPO:$DOCKERHUB_NAME on Docker Hub, following the GitHub statuses of $GITHUB_STATUS_REPO@$status_ref"
  echo "(Docker Hub automated build: ci/dockercloud-stage; Jenkins build: job $jenkins_job)"

  while true; do
    sleep 20
    now=$(date +%s)

    get_github_build_states "$GITHUB_STATUS_REPO" "$status_ref" "$since" "$jenkins_job"

    report="Docker Hub build: $github_dockerhub_state, Jenkins build: $github_jenkins_state"
    if [[ "$report" != "$last_report" ]]; then
      echo "$(date -u +%H:%M:%S) $report"
      last_report=$report
    fi

    if [[ "$DOCKERHUB_NAME" == "latest" ]]; then
      if [[ "$github_dockerhub_state" == "success" || "$github_jenkins_state" == "success" ]] && dockerhub_tag_ready "$DOCKERHUB_REPO" latest "$since"; then
        echo "$DOCKERHUB_REPO:latest was pushed and its build succeeded"
        exit 0
      fi
    elif dockerhub_tag_ready "$DOCKERHUB_REPO" "$DOCKERHUB_NAME"; then
      echo "Found $DOCKERHUB_REPO:$DOCKERHUB_NAME on Docker Hub"
      if [[ "$github_dockerhub_state" == "failure" || "$github_dockerhub_state" == "error" ]]; then
        echo "Note: the Docker Hub automated build failed ($github_dockerhub_url); the image comes from the Jenkins build. Disable the automated build if Jenkins pushes this image."
      fi
      exit 0
    fi

    dockerhub_failed=""
    if [[ "$github_dockerhub_state" == "failure" || "$github_dockerhub_state" == "error" ]]; then
      dockerhub_failed=yes
    fi

    case "$github_jenkins_state" in
      pending)
        # Jenkins is still building: it may push the image even if Docker Hub failed
        jenkins_done_at=0
        ;;
      failure|error)
        if [ -n "$dockerhub_failed" ]; then
          echo "Both builds of $DOCKERHUB_REPO:$DOCKERHUB_NAME failed:"
          echo " Docker Hub: $github_dockerhub_url"
          echo " Jenkins: $github_jenkins_url"
          exit 1
        fi
        ;;
      *)
        # success or none: Docker Hub builds the image, unless Jenkins just pushed it
        if [ -n "$dockerhub_failed" ] && [[ "$github_jenkins_state" == "success" && "$DOCKERHUB_NAME" != "latest" ]]; then
          sleep 30
          if dockerhub_tag_ready "$DOCKERHUB_REPO" "$DOCKERHUB_NAME"; then
            echo "Found $DOCKERHUB_REPO:$DOCKERHUB_NAME on Docker Hub, pushed by the Jenkins build"
            echo "Note: the Docker Hub automated build failed ($github_dockerhub_url). Disable the automated build if Jenkins pushes this image."
            exit 0
          fi
        fi
        if [ -n "$dockerhub_failed" ]; then
          echo "Build $DOCKERHUB_REPO:$DOCKERHUB_NAME failed on Docker Hub, please check it: $github_dockerhub_url"
          exit 1
        fi
        ;;
    esac

    if [[ "$github_jenkins_state" == "success" || "$github_jenkins_state" == "failure" || "$github_jenkins_state" == "error" ]] && [[ "$github_dockerhub_state" == "none" ]]; then
      if [ "$jenkins_done_at" -eq 0 ]; then
        jenkins_done_at=$now
        echo "Jenkins build finished ($github_jenkins_state, $github_jenkins_url), waiting up to $TIME_TO_WAIT_AFTER_JENKINS minutes for the image or a Docker Hub result"
      elif [ $(( now - jenkins_done_at )) -ge $(( TIME_TO_WAIT_AFTER_JENKINS * 60 )) ]; then
        echo "No $DOCKERHUB_REPO:$DOCKERHUB_NAME image and no Docker Hub result $TIME_TO_WAIT_AFTER_JENKINS minutes after the Jenkins build ($github_jenkins_state): $github_jenkins_url"
        exit 1
      fi
    fi

    if [[ "$github_dockerhub_state" == "none" && "$github_jenkins_state" == "none" ]]; then
      # Docker Hub reports only when its build ends, so "nothing yet" can also be a
      # Docker Hub build in progress
      if [ "$now" -ge "$no_result_deadline" ]; then
        echo "There was a problem, no image and no build result of $DOCKERHUB_REPO:$DOCKERHUB_NAME in $TIME_TO_WAIT_NO_RESULT minutes!"
        exit 1
      fi
      # one trigger, in case the Docker Hub webhook was lost; more could start
      # duplicate builds, as a running Docker Hub build is not visible here
      if [ -n "$DOCKERHUB_TRIGGER" ] && [ -z "$triggered" ] && [ "$now" -ge "$start_deadline" ]; then
        triggered=yes
        echo "No build reported in $(( TIME_TO_WAIT_START * 10 )) seconds, will use the trigger to start the Docker Hub build"
        TRIGGER_TYPE="Tag"
        TRIGGER_NAME="$DOCKERHUB_NAME"
        if [ -n "$GIT_COMMIT" ]; then
          TRIGGER_TYPE="Branch"
        fi
        if [[ "$DOCKERHUB_NAME" == "latest" ]]; then
          TRIGGER_TYPE="Branch"
          TRIGGER_NAME="master"
        fi
        curl -s -o /dev/null -w "Trigger response: %{http_code}\n" -H "Content-Type: application/json" --data "{\"source_type\": \"$TRIGGER_TYPE\", \"source_name\": \"$TRIGGER_NAME\"}" -X POST https://hub.docker.com/api/build/v1/source/$DOCKERHUB_TRIGGER || true
      fi
    fi

    if [ "$now" -ge "$release_deadline" ]; then
      echo "Timeout: $DOCKERHUB_REPO:$DOCKERHUB_NAME not on Docker Hub after $(( TIME_TO_WAIT_START * 10 / 60 + TIME_TO_WAIT_RELEASE )) minutes ($report)"
      exit 1
    fi
  done
fi

    echo "-------------------------------------------------------------------------------"
    wait_in_case_of_error=15
    echo "Wait $TIME_TO_WAIT_START *10 seconds for the build $DOCKERHUB_REPO:$DOCKERHUB_NAME to be started on DockerHub"

    while [ $TIME_TO_WAIT_START  -ge 0 ]; do
        sleep 10
        TIME_TO_WAIT_START=$(( $TIME_TO_WAIT_START - 1 ))
        get_dockerhub_buildhistory ${DOCKERHUB_REPO}
        	
	if [ -n "$GIT_COMMIT" ]; then
            FOUND_BUILD=$( echo $buildhistory | jq  ".objects[] | select(.build_tag==\"$DOCKERHUB_NAME\" and .commit==\"$GIT_COMMIT\" and .state == (\"Failed\",\"Success\",\"Pending\",\"In progress\", \"Building\") ) | length" | wc -l )
	else
	    FOUND_BUILD=$( echo $buildhistory | jq  ".objects[] | select(.build_tag==\"$DOCKERHUB_NAME\" and .state == (\"Success\",\"Pending\",\"In progress\", \"Building\") ) | length" | wc -l )
        fi
	
        if [ $FOUND_BUILD -gt 0 ];then
          echo "DockerHub started the $DOCKERHUB_REPO:$DOCKERHUB_NAME release"
          break
	else
	  echo "DockerHub - can't find $DOCKERHUB_REPO:$DOCKERHUB_NAME"
        fi
        if [ -n "$DOCKERHUB_TRIGGER" ] && ! (( TIME_TO_WAIT_START % 10 )); then
            echo "Over one minute passed, build not starting , will use trigger to re-start build"

	    TRIGGER_TYPE="Tag"
	    TRIGGER_NAME="$DOCKERHUB_NAME"
	    if [ -n "$GIT_COMMIT" ]; then
                 TRIGGER_TYPE="Branch"
	    fi
	    if [[ "$DOCKERHUB_NAME" == "latest" ]]; then
                 TRIGGER_TYPE="Branch"
                 TRIGGER_NAME="master"
	    fi

            curl -i -H "Content-Type: application/json" --data "{\"source_type\": \"$TRIGGER_TYPE\", \"source_name\": \"$TRIGGER_NAME\"}" -X POST https://hub.docker.com/api/build/v1/source/$DOCKERHUB_TRIGGER
        fi
    done

     if [ $TIME_TO_WAIT_START  -lt 0 ]; then
       echo "There was a problem in DockerHub, build $DOCKERHUB_REPO:$DOCKERHUB_NAME not started!"
       exit 1
     fi
     echo "-------------------------------------------------------------------------------"
     echo "Waiting for the build $DOCKERHUB_REPO:$DOCKERHUB_NAME  to be finished on DockerHub"
     waiting=0
     while [ $TIME_TO_WAIT_RELEASE -ge 1 ]; do
        TIME_TO_WAIT_RELEASE=$(( $TIME_TO_WAIT_RELEASE - 1 ))
        waiting=$(( $waiting + 1 ))
	get_dockerhub_buildhistory ${DOCKERHUB_REPO}
        dockerhub_down=30
        while [ $(echo "$buildhistory" | grep -c "build_tag" ) -eq 0 ] && [ $dockerhub_down -gt 0 ]; do
           echo "Received unexpected response from DockerHub"
           echo "$buildhistory"
           get_dockerhub_buildhistory ${DOCKERHUB_REPO}
           sleep 60
           dockerhub_down=$(( $dockerhub_down - 1 ))
        done

         if [ $dockerhub_down -eq 0 ]; then
            echo "DockerHub down more than 30 minutes, exiting"
            exit 1
         fi

         get_dockerhub_buildhistory ${DOCKERHUB_REPO}
	 
	 if [ -n "$GIT_COMMIT" ]; then
            build_status=$( echo $buildhistory | jq  -r ".objects[] | select(.build_tag==\"$DOCKERHUB_NAME\" and .commit==\"$GIT_COMMIT\" ).state" | head -n 1 )
 	 else
	    build_status=$( echo $buildhistory | jq  -r ".objects[] | select(.build_tag==\"$DOCKERHUB_NAME\").state" | head -n 1 )
         fi
		
        if [[ ! $build_status == "Pending" ]] && [[ ! $build_status == "In progress" ]] && [[ ! $build_status == "Success" ]] && [ $wait_in_case_of_error -gt 0 ]; then
		echo "Build  $DOCKERHUB_REPO:$DOCKERHUB_NAME failed on DockerHub ( status $build_status), will wait $wait_in_case_of_error in case it will be ok"
         wait_in_case_of_error=$(( $wait_in_case_of_error - 1 ))
        fi

        if [[ ! $build_status == "Pending" ]] && [[ ! $build_status == "In progress" ]] && [[ ! $build_status == "Success" ]] && [ $wait_in_case_of_error -eq 0 ]; then
         echo "Build  $DOCKERHUB_REPO:$DOCKERHUB_NAME failed on DockerHub( status $build_status), please check it!!!"
         exit 1
        fi
        if [[ $build_status == "Success" ]]; then
         echo "Build  $DOCKERHUB_REPO:$DOCKERHUB_NAME done successfully on DockerHub"
         break
        fi
        if ! (( waiting % 5 )); then
          echo "Waiting $waiting minutes, build still in progress on DockerHub (status $build_status)"
        fi
        sleep 60
     done

     if [ $TIME_TO_WAIT_RELEASE  -eq 0 ]; then
       echo "There was a problem in DockerHub, build $DOCKERHUB_REPO:$DOCKERHUB_NAME not finished!"
       exit 1
     fi

     echo "-------------------------------------------------------------------------------"



