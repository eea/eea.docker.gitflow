#!/bin/bash

set -e

git clone $GIT_SRC
cd $GIT_NAME


githubApiUrl="https://api.github.com/repos/${GIT_ORG}/${GIT_NAME}"

. /common_functions


update_file()
{
 location=$1
 message=$2
 url="$githubApiUrl/contents/$location";

 valid_curl_get_result "$url?ref=${GIT_CHANGE_BRANCH}" sha

 sha_file=$(echo $curl_result |  jq -r '.sha // empty')
 
 valid_curl_put_result $url "{\"message\": \"${message}\", \"sha\": \"${sha_file}\", \"committer\": { \"name\": \"${GIT_USERNAME}\", \"email\": \"${GIT_EMAIL}\" }, \"branch\": \"${GIT_CHANGE_BRANCH}\", \"content\": \"$(printf '%s' $(cat $location | base64))\"}"

 echo "$location updated successfully"
}


create_file()
{
 location=$1
 message=$2
 url="$githubApiUrl/contents/$location";

 valid_curl_put_result $url "{\"message\": \"${message}\", \"committer\": { \"name\": \"${GIT_USERNAME}\", \"email\": \"${GIT_EMAIL}\" }, \"branch\": \"${GIT_CHANGE_BRANCH}\", \"content\": \"$(printf '%s' $(cat $location | base64))\"}"

 echo "$location created successfully"
}

update_versionfile_withvalue()
{
 version=$1
 echo $version > $GIT_VERSIONFILE
 update_file $GIT_VERSIONFILE "Updated version to $version"
 echo "Version file updated to  $version"
}


update_versionfile()
{
 update_versionfile_withvalue $(echo $1 | awk '{printf "%.1f-dev0", $1 + 0.1}' )
}


has_pyproject()
{
 # a [project] table in pyproject.toml holds the package metadata, setuptools then
 # ignores the same values from setup.py (setup.py is optional)
 [ -f pyproject.toml ] && grep -q '^\[project\]' pyproject.toml
}

pyproject_metadata()
{
 # the package metadata (PKG-INFO headers) as the build backend from pyproject.toml generates it,
 # built in an isolated environment with the [build-system] requirements
 local out err=/tmp/pyproject_metadata.err
 # the default runner of project_wheel_metadata hides the backend output, send it to stderr
 # so the setuptools error is shown when the metadata build fails
 if out=$(python -c 'import os, subprocess, sys
import build.util

def runner(cmd, cwd=None, extra_environ=None):
    env = dict(os.environ, **(extra_environ or {}))
    subprocess.check_call(cmd, cwd=cwd, env=env, stdout=sys.stderr)

m = build.util.project_wheel_metadata(".", runner=runner)
for key, value in m.items():
    print("%s: %s" % (key, " ".join(str(value).split())))' 2>"$err"); then
   echo "$out"
   return 0
 fi
 echo "Could not build the package metadata from pyproject.toml, the build backend reported:" >&2
 cat "$err" >&2
 return 1
}

metadata_field()
{
 # value of a field from pyproject_metadata output, eg. metadata_field "$metadata" Keywords
 echo "$1" | grep -i "^$2: " | head -n 1 | cut -d: -f2- | sed -E 's/^ +| +$//g'
}

get_egg_name()
{
 # read the name from pyproject.toml or setup.py, fallback to GIT_NAME
 local name=""
 if has_pyproject; then
   # name can not be dynamic in [project], read it without building the metadata
   name=$(awk '/^\[/{p=($0 ~ /^\[project\][[:space:]]*$/)} p' pyproject.toml | grep -m 1 -E '^[[:space:]]*name[[:space:]]*=' | cut -d= -f2- | tr -d " \"'")
 elif [ -f setup.py ]; then
   name=$(python setup.py --name 2>/dev/null | tail -n 1)
 fi
 echo "${name:-$GIT_NAME}"
}

check_package_keywords()
{
 # eggrepo (clue.relmgr) returns a 500 on /d/<egg>/ for a package without keywords,
 # as new setuptools no longer writes an empty Keywords field in PKG-INFO
 echo "Check if the package has keywords"
 if has_pyproject; then
   if [ -z "$package_metadata" ]; then
     package_metadata=$(pyproject_metadata || true)
   fi
   if [ -z "$package_metadata" ]; then
     echo "Could not get the package metadata from pyproject.toml, check that 'python -m build --sdist' works"
     exit 1
   fi
   egg_keywords=$(metadata_field "$package_metadata" Keywords | tr -d ' ,')
   if [ -z "$egg_keywords" ]; then
     echo "Did not find keywords, please add them to the [project] table in pyproject.toml, eg. keywords = [\"EEA\", \"Add-ons\", \"Plone\", \"Zope\"]"
     echo "Keywords set in setup.py are ignored when pyproject.toml has a [project] table"
     echo "Packages without keywords break the package page on the EEA egg repository"
     exit 1
   fi
   echo "Passed check: package has keywords"
 elif [ -f setup.py ]; then
   if egg_keywords=$(python setup.py --keywords 2>/dev/null); then
     egg_keywords=$(echo "$egg_keywords" | tail -n 1 | tr -d ' ,')
   else
     echo "Could not run setup.py, checking keywords with grep"
     egg_keywords=$(grep -E "^[[:space:]]*keywords[[:space:]]*=[[:space:]]*[[(]?[[:space:]]*[\"'][[:alnum:]]" setup.py || true)
   fi
   if [ -z "$egg_keywords" ] || [ "$egg_keywords" == "UNKNOWN" ]; then
     echo "Did not find keywords in setup.py, please add them, eg. keywords=\"EEA Add-ons Plone Zope\""
     echo "Packages without keywords break the package page on the EEA egg repository"
     exit 1
   fi
   echo "Passed check: package has keywords"
 fi
}

egg_name_regex()
{
 # pip treats - _ . as the same separator, use with case insensitive matching
 echo "$1" | sed -E 's/[-_.]+/[-_.]+/g'
}

calculate_version()
{
 echo "$@" | awk -F. '{ printf("%d%03d%03d%03d\n", $1,$2,$3,$4); }'; 
}

update_plone_config()
{
PLONE_GITNAME=$1
VERSIONS_PATH=$2
# matches the egg name with any of the - _ . separators, eg. eea.foo, eea_foo, eea-foo
local egg_re=$(egg_name_regex "$EGG_NAME")
BRANCH_NAME=master

if [ -n "$3" ]; then
    BRANCH_NAME=$3
fi


echo "Starting the update of $PLONE_GITNAME $VERSIONS_PATH, on branch $BRANCH_NAME"

curl -s -X GET  -H "Authorization: bearer $GIT_TOKEN"  -H "Accept: application/vnd.github.VERSION.raw" "https://api.github.com/repos/${GIT_ORG}/${PLONE_GITNAME}/contents/${VERSIONS_PATH}?ref=${BRANCH_NAME}"  > versions.cfg


if [ $(grep -c "\[versions\]" versions.cfg) -eq 0 ]; then
   echo "There was a problem getting the versions file"
   cat versions.cfg
   exit 1
fi

if [ $(grep -ciE "^${egg_re} =" versions.cfg) -eq 0 ]; then
  echo "Could not find ${EGG_NAME} release in ${PLONE_GITNAME} in ${VERSIONS_PATH} on branch $BRANCH_NAME, skipping upgrade"
  return
fi

# all the names the egg is written with in the file, eg. eea.foo and eea_foo
local egg_name=$(grep -iE "^${egg_re} =" versions.cfg | awk '{print $1}' | sort -u | xargs)

if [ $(grep -iE "DISABLE auto-release:.*${egg_re}[ ]*$" versions.cfg | wc -l) -gt 0 ]; then
  echo "Found this line in versions.cfg:"
  grep -iE -n "DISABLE auto-release.*${egg_re}[ ]*$" versions.cfg
  echo "Will not update the version of egg ${egg_name} as auto-release is disabled"
  return
fi

if [ $(grep -iE "^${egg_re} =" versions.cfg | grep -vc " = $version$") -eq 0 ]; then
    echo "${PLONE_GITNAME} versions file already updated with '${egg_name} = $version' on branch $BRANCH_NAME, skipping"
    return
fi

old_version=$( grep -iE "^${egg_re} =" versions.cfg | grep -v " = $version$" | head -n 1 | awk '{print $3}')
if [ $(calculate_version $version) -gt $(calculate_version $old_version) ]; then 
   check_version_bigger="OK"
fi
   
if [[ "${old_version}" == "${version}-dev"* ]]; then 
      check_version_bigger="OK"
fi

if [[ ! $check_version_bigger == "OK" ]]; then
      echo "${version} is smaller than the version from ${PLONE_GITNAME} - ${old_version}, skipping"
      return
fi
echo "Updating ${PLONE_GITNAME} versions file on branch $BRANCH_NAME with released version on ${egg_name}"

valid_curl_get_result "https://api.github.com/repos/${GIT_ORG}/${PLONE_GITNAME}/contents/${VERSIONS_PATH}?ref=${BRANCH_NAME}" sha

sha_versionfile=$(echo $curl_result |  jq -r '.sha // empty')

sed -i -E "s/^(${egg_re}) =.*/\1 = $version/I" versions.cfg

valid_curl_put_result "https://api.github.com/repos/${GIT_ORG}/${PLONE_GITNAME}/contents/${VERSIONS_PATH}" "{\"message\": \"Release ${GIT_NAME} $version\", \"sha\": \"${sha_versionfile}\",\"branch\": \"${BRANCH_NAME}\", \"committer\": { \"name\": \"${GIT_USERNAME}\", \"email\": \"${GIT_EMAIL}\" }, \"content\": \"$(printf '%s' $(cat versions.cfg | base64))\"}" 

echo "${PLONE_GITNAME} versions file on branch $BRANCH_NAME updated succesfully with '${egg_name} = $version'"

}

update_plone_constraints()
{
PLONE_GITNAME=$1
VERSIONS_PATH=$2
# matches the egg name with any of the - _ . separators, eg. eea.foo, eea_foo, eea-foo
local egg_re=$(egg_name_regex "$EGG_NAME")
BRANCH_NAME=master

if [ -n "$3" ]; then
    BRANCH_NAME=$3
fi


echo "Starting the update of $PLONE_GITNAME $VERSIONS_PATH, on branch $BRANCH_NAME"

curl -s -X GET  -H "Authorization: bearer $GIT_TOKEN"  -H "Accept: application/vnd.github.VERSION.raw" "https://api.github.com/repos/${GIT_ORG}/${PLONE_GITNAME}/contents/${VERSIONS_PATH}?ref=${BRANCH_NAME}"  > constraints.txt


if [ $(grep -c "==" constraints.txt) -eq 0 ] && [ $(grep -c eggrepo constraints.txt) -eq 0 ]; then
   echo "There was a problem getting the constraints file"
   cat constraints.txt
   exit 1
fi

if [ $(grep -ciE "^${egg_re}==" constraints.txt) -eq 0 ]; then
  echo "Could not find ${EGG_NAME} release in ${PLONE_GITNAME} in ${VERSIONS_PATH} on branch $BRANCH_NAME, skipping upgrade"
  return
fi

# all the names the egg is written with in the file, eg. eea.foo and eea_foo
local egg_name=$(grep -iE "^${egg_re}==" constraints.txt | awk -F'==' '{print $1}' | sort -u | xargs)

if [ $(grep -iE "^${egg_re}==" constraints.txt | grep -vc "==$version$") -eq 0 ]; then
    echo "${PLONE_GITNAME} versions file already updated with '${egg_name}==$version' on branch $BRANCH_NAME, skipping"
    return
fi

old_version=$( grep -iE "^${egg_re}==" constraints.txt | grep -v "==$version$" | head -n 1 | awk -F'==' '{print $2}')
if [ $(calculate_version $version) -gt $(calculate_version $old_version) ]; then 
   check_version_bigger="OK"
fi
   
if [[ "${old_version}" == "${version}-dev"* ]]; then 
      check_version_bigger="OK"
fi

if [[ ! $check_version_bigger == "OK" ]]; then
      echo "${version} is smaller than the version from ${PLONE_GITNAME} - ${old_version}, skipping"
      return
fi
echo "Updating ${PLONE_GITNAME} contstraints file on branch $BRANCH_NAME with released version on ${egg_name}"

valid_curl_get_result "https://api.github.com/repos/${GIT_ORG}/${PLONE_GITNAME}/contents/${VERSIONS_PATH}?ref=${BRANCH_NAME}" sha

sha_versionfile=$(echo $curl_result |  jq -r '.sha // empty')

sed -i -E "s/^(${egg_re})==.*/\1==$version/I" constraints.txt

valid_curl_put_result "https://api.github.com/repos/${GIT_ORG}/${PLONE_GITNAME}/contents/${VERSIONS_PATH}" "{\"message\": \"Release ${GIT_NAME} $version\", \"sha\": \"${sha_versionfile}\",\"branch\": \"${BRANCH_NAME}\", \"committer\": { \"name\": \"${GIT_USERNAME}\", \"email\": \"${GIT_EMAIL}\" }, \"content\": \"$(printf '%s' $(cat constraints.txt | base64))\"}" 

echo "${PLONE_GITNAME} contstraints file on branch $BRANCH_NAME updated succesfully with '${egg_name}==$version'"

}

EGG_NAME=$(get_egg_name)
echo "Using egg name ${EGG_NAME}"

if [ ! -z "$GIT_CHANGE_ID" ]; then
        GIT_BRANCH=PR-${GIT_CHANGE_ID}
        git fetch origin pull/$GIT_CHANGE_ID/head:$GIT_BRANCH
        files_changed=$(git --no-pager diff --name-only $GIT_BRANCH $(git merge-base $GIT_BRANCH master))


        git checkout $GIT_BRANCH
        if [ ! -f $GIT_VERSIONFILE ]; then
            GIT_VERSIONFILE="src/$GIT_VERSIONFILE"
        fi

        if [ $(echo $files_changed | grep $GIT_VERSIONFILE | wc -l) -eq 0 ]; then
             echo "Files changed: $files_changed"
	     echo "Version file: $GIT_VERSIONFILE"
	     echo "Did not find version file changed"
             old_version=$(printf '%s' $(cat $GIT_VERSIONFILE))
	     
	     git fetch --tags
             if [ $(git tag | grep -c "^$old_version$" ) -ne 0 ]; then
               update_versionfile $old_version
               echo "Version file updated to default value ( last release +0.1), will stop execution "
               #exit 0
	     else
	       echo "Did not find version $old_version in tags, will keep the same version as in in master, as it is unreleased"
             fi
        fi

        version=$(printf '%s' $(cat $GIT_VERSIONFILE))
        echo "Version is $version"
        echo "Passed check: Version file updated"


        git fetch --tags
        if [ $(git tag | grep -c "^$version$" ) -ne 0 ]; then
         echo "Version already present in tags, so will set it to default value - last release + 0.1"
         get_last_tag
         update_versionfile $latestTag
         echo "Fixed check: Version is not present in git tags"
         #exit 0
	else
         echo "Passed check: Version is not present in git tags"
	fi
     
        if [[ ! $version  =~ ^[0-9]+\.[0-9]+$ ]] ; then

         if [[  $version  =~ ^[0-9]+\.[0-9]+[\.|-]dev[0-9]*$ ]] ; then
             new_version=$(echo $version | cut -d. -f1,2 | cut -d- -f1,1 )
	     echo "Version format from version.txt is not ok, will set it to $new_version"
             update_versionfile_withvalue $new_version
             echo "Removed dev from version file"
             #exit 0
         else
           echo "Version ${version} does not respect format: \"number.number\", so will set it to default value - last release + 0.1"
           get_last_tag
           update_versionfile $latestTag
           echo "Fixed check: Version format is number.number"
           #exit 0
	 fi
	else
	   echo "Passed check: Version format is number.number"
        fi

	

        if [ $(git tag | wc -l) -eq 0 ]; then
             echo "Passed check: New version is bigger than last released version (no versions released yet)"
        else
                get_last_tag
                biggest_version=$(echo "$version
$latestTag" | sort --sort=version | tail -n 1 )

                if [[ $bigger_version == "$latestTag" ]]; then
                 echo "Version ${version} is smaller than last version ${latestTag}, will set it ${latestTag} + 0.1"
                 update_versionfile $latestTag
                 echo "Fixed check: New version is bigger than last released version"
                 #exit 0
	        else
                  echo "Passed check: New version is bigger than last released version"

		fi
        fi

        if has_pyproject; then
          # readme is the long description (the PyPI project page), like long_description in
          # setup.py; setuptools sets its content type from the file extension, so only the
          # file is needed. eggrepo (clue.relmgr) renders it with docutils, which fails on a
          # missing description. Checked before the metadata build, as setuptools also fails
          # without readme when setup.py still sets long_description
          echo "Check if readme exists in pyproject.toml"
          if [ $(awk '/^\[/{p=($0 ~ /^\[project\][[:space:]]*$/)} p' pyproject.toml | grep -cE '^[[:space:]]*readme[[:space:]]*=|^[[:space:]]*dynamic[[:space:]]*=.*"readme"') -eq 0 ]; then
                readme_file=""
                for file in README.rst README.md; do
                        if [ -f $file ]; then
                                readme_file=$file
                                break
                        fi
                done
                if [ -z "$readme_file" ]; then
                        echo "Did not find readme in pyproject.toml nor a README.rst or README.md file, please add one and set it in the [project] table, eg. readme = \"README.rst\""
                        echo "Packages without a long description break the package page on the EEA egg repository"
                        exit 1
                fi
                echo "Did not find readme in pyproject.toml, will add it with the existing $readme_file"
                cp pyproject.toml /tmp/pyproject.toml
                sed -i "0,/^\[project\][[:space:]]*$/s//[project]\nreadme = \"$readme_file\"/" pyproject.toml
                if [ $(diff pyproject.toml /tmp/pyproject.toml | wc -l) -gt 0 ]; then
                   update_file pyproject.toml "Updated pyproject.toml, added readme - needs review"
                else
                   echo "There is a problem with your pyproject.toml, check that it has a [project] table"
                   exit 1
                fi
          fi

          echo "Found a [project] table in pyproject.toml, reading the package metadata with the build backend"
          package_metadata=$(pyproject_metadata || true)
          if [ -z "$package_metadata" ]; then
                echo "Could not get the package metadata from pyproject.toml, check that 'python -m build --sdist' works"
                exit 1
          fi
          description_content_type=$(metadata_field "$package_metadata" Description-Content-Type)
          echo "Description content type is ${description_content_type:-not set}"
          echo "Passed check: package metadata is valid"

        else

        echo "Check if long_description_content_type exists in setup.py"

        if [ $(grep -c long_description_content_type setup.py) -eq 0 ]; then
                echo "Did not find long_description_content_type in setup.py, will add it to the default - RST"
                if [ -f README.rst ]; then
		        cp setup.py /tmp/setup.py
                        new_line=$(grep '^ *long_description=.*' setup.py | sed 's#long_description=.*#long_description_content_type="text/x-rst",#')
                        sed -i "/^ *long_description=.*/i\\${new_line}" setup.py
			if [ $(diff setup.py /tmp/setup.py | wc -l) -gt 0 ]; then
                           update_file setup.py "Updated setup.py, added long_description_content_type - needs review"
			else
			   echo "There is a problem with your setup.py, check that it has long_description, long_description_content_type and description values"
			   exit 1
			fi   
                else
                        echo "Please add a long_description_content_type to setup.py, README.rst was not found"
                fi
        fi

        # eggrepo (clue.relmgr) renders the long description with docutils, which fails on a
        # missing one; setuptools prints None for it (UNKNOWN in old versions)
        echo "Check if long_description exists in setup.py"
        if long_description=$(python setup.py --long-description 2>/dev/null); then
                long_description=$(echo "$long_description" | tr -d '[:space:]')
        else
                echo "Could not run setup.py, checking long_description with grep"
                long_description=$(grep -E "^[[:space:]]*long_description[[:space:]]*=[[:space:]]*[^[:space:]\"']|^[[:space:]]*long_description[[:space:]]*=[[:space:]]*[\"'][^\"']" setup.py || true)
        fi
        if [ -z "$long_description" ] || [ "$long_description" == "UNKNOWN" ] || [ "$long_description" == "None" ]; then
                echo "Did not find long_description in setup.py, please add it, eg. long_description=open(\"README.rst\").read() + \"\\n\" + open(os.path.join(\"docs\", \"HISTORY.txt\")).read()"
                echo "Packages without a long description break the package page on the EEA egg repository"
                exit 1
        fi
        echo "Passed check: setup.py has long_description"

        if [ $(grep -c 'long_description_content_type=.*text/x-rst.*' setup.py) -eq 1 ]; then
                description_content_type="text/x-rst"
        fi

        fi

        check_package_keywords

        if [[ "$description_content_type" == "text/x-rst"* ]]; then
                echo "Check HISTORYFILE rst format"
                if [ -f "$GIT_HISTORYFILE" ]; then
                        # fix "Title underline too short" 
			if [ $( grep -c "^---------------------$"  "$GIT_HISTORYFILE" ) -gt 0 ]; then
				sed -i "s/^---------------------$/--------------------------/g" "$GIT_HISTORYFILE" 
				echo "Fixed short title underlines"
                                update_file $GIT_HISTORYFILE "Fixed short title underlines in changelog"
				#exit 0
			fi

                        rstcheck --report-level warning $GIT_HISTORYFILE
						rst2html --halt=warning $GIT_HISTORYFILE > /dev/null

                fi
                if [ -f "README.rst" ]; then
                        echo "Check README.rst format"
                        rstcheck --report-level warning README.rst
						rst2html --halt=warning README.rst > /dev/null
                fi
                echo "Passed check: README.rst and $GIT_HISTORYFILE have correct RST format"
	fi

	namespace=$(echo $GIT_VERSIONFILE |  cut -d'/' -f1)
	if [ -f MANIFEST.in ]; then
          	echo "Checking MANIFEST.in file and fixing it"

                if [ $( grep -c "include.*txt.*"   MANIFEST.in ) -eq 0 ] || [ $( grep -c "graft docs"   MANIFEST.in ) -eq 0 ] || [ $( grep -c "graft $namespace"   MANIFEST.in ) -eq 0 ]; then
			echo "Did not find correct MANIFEST.in file, will re-set it to default value"
			echo "include *.md *.rst *.txt
graft docs
graft ${namespace}
global-exclude *pyc
global-exclude *~
global-exclude *.un~
global-include *.mo" > MANIFEST.in
                       update_file MANIFEST.in "Updated MANIFEST.in, recreated it from template using $namespace - needs review"
		fi
                echo "Passed check: MANIFEST.in contains docs and files"
	else
	        echo "include *.md *.rst *.txt
graft docs
graft ${namespace}
global-exclude *pyc
global-exclude *~
global-exclude *.un~
global-include *.mo" > MANIFEST.in
                 create_file MANIFEST.in "Created MANIFEST.in from template using $namespace - needs review"
		 #exit 0
	fi

        if [ $(echo $files_changed | grep $GIT_HISTORYFILE | wc -l) -eq 0 ]; then
             echo "Did not find $GIT_HISTORYFILE in the files changed in the PR:"
	     echo "$files_changed"	
	     if [ $( grep -cE "^$version -.*" $GIT_HISTORYFILE ) -eq 0 ]; then
	       echo "Did not find $version entry in  $GIT_HISTORYFILE, will populate it with default values"
               echo "Changelog
=========

$version - ($(date +"%Y-%m-%d"))
---------------------------
* Change: $GIT_CHANGE_TITLE [$GIT_CHANGE_AUTHOR]
$(sed '1,2'd $GIT_HISTORYFILE)" > $GIT_HISTORYFILE

              update_file $GIT_HISTORYFILE "Updated changelog - needs review"

              echo "History file updated with default lines ( version, date and PR title  and user )"
              #exit 0
	    else
	      echo "Found $version entry in  $GIT_HISTORYFILE, so will skip updating it "
	    fi
        fi


        update_changelog=0
        
	if [ $( awk '/unreleased/,/\*/' $GIT_HISTORYFILE | grep -c '^--*$') -eq 2 ]; then
          line_nr=$(grep -n unreleased $GIT_HISTORYFILE | head -n 1 | awk -F':' '{print $1}')
          let line_nr=line_nr+2
	  sed -i "${line_nr}i* Change: $GIT_CHANGE_TITLE"  $GIT_HISTORYFILE
          let line_nr=line_nr+1	  
	  sed -i "${line_nr}i\  [$GIT_CHANGE_AUTHOR]"  $GIT_HISTORYFILE
	  
          echo "History file updated - added Pull request title and author after unreleased"
	  update_changelog=1
        fi

	if [ $(grep -c "(unreleased)"  $GIT_HISTORYFILE) -gt 0 ]; then
          sed -i "s/(unreleased)/($(date +"%Y-%m-%d"))/g" $GIT_HISTORYFILE
          echo "History file updated - replaced unreleased with date"
          update_changelog=1
        fi

        if [ $(grep -cE "^[0-9]+\.[0-9]+.dev[0-9]*" $GIT_HISTORYFILE) -gt 0 ]; then
           sed -i -r "s/(^[0-9]+\.[0-9]+).dev[0-9]*/\1/" $GIT_HISTORYFILE
           echo "History file updated -  removed dev version"
           update_changelog=1
        fi

        if [ $update_changelog -eq 1 ]; then
           update_file $GIT_HISTORYFILE "Updated changelog - removed develop information"
           echo "History file updated -  removed dev version"
           #exit 0
        fi

        echo "Passed check: History file updated"


        echo "Passed all checks"
fi


if [[ "$GIT_BRANCH" == "master" ]] || [[ " $GIT_RELEASE_BRANCHES " == *" $GIT_BRANCH "* ]]; then

        echo "Running release on branch $GIT_BRANCH"
		git checkout $GIT_BRANCH
		
        #check if release already exists
        if [ ! -f $GIT_VERSIONFILE ]; then
            GIT_VERSIONFILE="src/$GIT_VERSIONFILE"
        fi
		echo "GIT_VERSIONFILE is $GIT_VERSIONFILE"
		cat $GIT_VERSIONFILE
		
        version=$(printf '%s' $(cat $GIT_VERSIONFILE))

        if [[ "$version" == *"-dev"* ]]; then 
	      echo "Version file not updated, still contains -dev, error" 
	      exit 1
  	    fi

        echo "--------------------------------------------------------------------------------------------------------------------"

        if [ ! -z "$EGGREPO_USERNAME$EGGREPO_PASSWORD$PYPI_USERNAME$PYPI_PASSWORD$PYPI_TOKEN" ]; then
          check_package_keywords

          echo "Compiling po files to mo"
          pocompile

          if has_pyproject; then
            # setup.py sdist ignores [build-system] and is deprecated; build installs the
            # pinned build requirements and does not need a setup.py
            python -m build --sdist --outdir dist .
          else
            python setup.py sdist --formats=gztar
          fi
          # sdist name depends on setuptools version, eg. eea_foo-1.0.tar.gz (new) or eea.foo-1.0.tar.gz (old)
          dist_file=$(cd dist && ls *-${version}.tar.gz | head -n 1)
          echo "Built dist/${dist_file}"
          # new format - lowercase, with - _ . replaced by _ ; old format - name from setup.py
          new_dist_file=$(echo "$EGG_NAME" | sed -E 's/[-_.]+/_/g' | tr '[:upper:]' '[:lower:]')-${version}.tar.gz
          old_dist_file=${EGG_NAME}-${version}.tar.gz
          # make sure both formats exist, whatever the setuptools version
          for file in ${new_dist_file} ${old_dist_file}; do
            if [ ! -f dist/${file} ]; then
              cp dist/${dist_file} dist/${file}
            fi
          done
          echo "--------------------------------------------------------------------------------------------------------------------"
        fi

        if [ ! -z "$EGGREPO_USERNAME$EGGREPO_PASSWORD" ]; then

          echo "Checking if version is released on EGGREPO"
          egg_releases=$(curl -s -i "${EGGREPO_URL}simple")


          if [ $(echo "$egg_releases" | grep -Ec "HTTP/[0-9\.]* (200|404)") -eq 0 ]; then
             echo "There was a problem with the EGG repository - HTTP response code not 200 or 404"
             echo "Please check ${EGGREPO_URL}d/${EGG_NAME,,}/"
             echo "$egg_releases"
             exit 1
          fi

          # release both formats, old plones still need the old one
          for file in $(echo ${new_dist_file} ${old_dist_file} | xargs -n 1 | sort -u); do
            if [ $(echo "$egg_releases" | grep -cF ">${file}<") -eq 0 ]; then
              echo "Starting the release ${file} on EEA repo"
              twine register -u ${EGGREPO_USERNAME} -p ${EGGREPO_PASSWORD} --repository-url ${EGGREPO_URL} dist/${file}
              twine upload -u ${EGGREPO_USERNAME} -p ${EGGREPO_PASSWORD} --repository-url ${EGGREPO_URL} dist/${file}
              echo "Release ${file} done on ${EGGREPO_URL}"
            else
              echo "Release ${file} already exists on EEA repo, skipping"
            fi
          done
          echo "--------------------------------------------------------------------------------------------------------------------"
        fi

        if [ ! -z "$PYPI_USERNAME$PYPI_PASSWORD$PYPI_TOKEN" ]; then
          echo "Checking if version is released on PyPi"

          pypi_releases=$(curl -i -sL "${PYPI_CHECK_URL}${EGG_NAME}/")


          if [ $(echo "$pypi_releases" | grep -Ec "HTTP/[0-9\.]* (200|404)") -eq 0 ]; then
             echo "There was a problem with the PIPY repository - HTTP response code not 200 or 404"
             echo "Please check ${PYPI_CHECK_URL}${EGG_NAME}/"
             echo "$pypi_releases"
             exit 1
          fi

          if [ $(echo "$pypi_releases" | grep -cE "HTTP/[0-9\.]* 404") -eq 1 ]; then
            echo "Egg will not be released on PyPi because it does not have any releases - ${PYPI_CHECK_URL}${EGG_NAME}/"
          else

            # PyPi accepts only one sdist per release, so any name format means it is released
            if [ $(echo "$pypi_releases" | grep -ciE ">$(egg_name_regex "$EGG_NAME")-${version}\.(tar\.gz|zip)<") -eq 0 ]; then
               echo "Starting the release ${new_dist_file} on PyPi repo"

               # PyPI only accepts API tokens, always with the username __token__;
               # the token may come in PYPI_TOKEN or, as a pypi- prefixed value, in PYPI_PASSWORD
               if [ -n "$PYPI_TOKEN" ]; then
                    pypi_user="__token__"
                    pypi_pass="$PYPI_TOKEN"
               elif [[ "$PYPI_PASSWORD" == pypi-* ]]; then
                    pypi_user="__token__"
                    pypi_pass="$PYPI_PASSWORD"
               else
                    pypi_user="$PYPI_USERNAME"
                    pypi_pass="$PYPI_PASSWORD"
               fi
               # env vars, not -u/-p, so the credentials do not show in the process list
               TWINE_USERNAME="$pypi_user" TWINE_PASSWORD="$pypi_pass" \
                    timeout 290 twine upload --non-interactive --verbose dist/${new_dist_file}

               echo "Release ${new_dist_file} done on PyPi"
            else
              echo "Release ${EGG_NAME}-${version} already exists on PyPi repo, skipping"
            fi
          fi
          echo "--------------------------------------------------------------------------------------------------------------------"
        fi

        #check if tag exiss
        if [ $(git tag | grep -c "^$version$") -eq 0 ]; then
         echo "Starting the creation of the tag $version on $GIT_BRANCH"
         export GIT_HISTORYFILE

	 /extractChangelog.sh $version
         body=$(cat releasefile | sed -E ':a;N;$!ba;s/\r{0,1}\n/\\n/g' | sed 's/"/\\\"/g' )


	 echo "Will release with body: $body"

         curl_result=$(curl -i -s -X POST -H "Authorization: bearer $GIT_TOKEN" --data "{\"tag_name\": \"$version\", \"target_commitish\": \"$GIT_BRANCH\", \"name\": \"$version\", \"body\":  \"$body\", \"draft\": false, \"prerelease\": false }"   https://api.github.com/repos/${GIT_ORG}/${GIT_NAME}/releases )

         if [ $( echo $curl_result | grep -cE "HTTP/[0-9\.]* 201" ) -eq 0 ]; then
            echo "There was a problem with the release"
	    echo "{\"tag_name\": \"$version\", \"target_commitish\": \"$GIT_BRANCH\", \"name\": \"$version\", \"body\":  \"$body\", \"draft\": false, \"prerelease\": false }" 
            echo $curl_result
            exit 1
         fi

         echo "Release $version succesfully created on $GIT_BRANCH"

        else
          echo "Tag $version already created, skipping"
        fi

        echo "--------------------------------------------------------------------------------------------------------------------"


        GITHUBURL=${githubApiUrl}/git

        curl -s -X GET  -H "Authorization: bearer $GIT_TOKEN"  -H "Accept: application/vnd.github.VERSION.raw" "${githubApiUrl}/contents/${GIT_VERSIONFILE}?ref=develop"  > ${GIT_VERSIONFILE}

        if [ $(grep -c ^$version$ ${GIT_VERSIONFILE}) -eq 1 ]; then
          echo "Found same version on develop as just released, will update it"

          curl -s -X GET  -H "Authorization: bearer $GIT_TOKEN"  -H "Accept: application/vnd.github.VERSION.raw" "${githubApiUrl}/contents/${GIT_HISTORYFILE}?ref=develop"  > ${GIT_HISTORYFILE}
          
          next_version=$( echo $version | awk '{printf "%.1f-dev0", $1 + 0.1}' )
          echo $next_version  > $GIT_VERSIONFILE
          echo "Changelog
=========

$next_version - (unreleased)
---------------------------
$(sed '1,2'd $GIT_HISTORYFILE)" > $GIT_HISTORYFILE

         valid_curl_get_result ${GITHUBURL}/refs/heads/develop object.sha
	 sha_develop=$(echo $curl_result |  jq -r '.object.sha // empty' )

         valid_curl_post_result ${GITHUBURL}/blobs "{\"content\": \"$(printf '%s' $(cat ${GIT_VERSIONFILE} | base64))\",\"encoding\": \"base64\" }" sha
         sha_version=$(echo $curl_result |  jq -r '.sha // empty')


         valid_curl_post_result ${GITHUBURL}/blobs "{\"content\": \"$(printf '%s' $(cat ${GIT_HISTORYFILE} | base64))\",\"encoding\": \"base64\" }" sha
         sha_history=$(echo $curl_result |  jq -r '.sha // empty')

         valid_curl_post_result  ${GITHUBURL}/trees "{\"base_tree\": \"${sha_develop}\",\"tree\": [{\"path\": \"${GIT_VERSIONFILE}\", \"mode\": \"100644\", \"type\": \"blob\", \"sha\": \"${sha_version}\" }, { \"path\": \"${GIT_HISTORYFILE}\", \"mode\": \"100644\", \"type\": \"blob\", \"sha\": \"${sha_history}\" }]}" sha

         sha_newtree=$(echo $curl_result |  jq -r '.sha // empty')

         # create commit

         valid_curl_post_result   ${GITHUBURL}/commits "{\"message\": \"Back to devel\", \"parents\": [\"${sha_develop}\"], \"tree\": \"${sha_newtree}\"}"  sha

         sha_new_commit=$(echo $curl_result |  jq -r '.sha // empty')


         # update branch to commit
         curl_result=$(curl -i -s -X PATCH -H "Authorization: bearer $GIT_TOKEN" --data " { \"sha\":\"$sha_new_commit\"}" ${GITHUBURL}/refs/heads/develop)

         if [ $( echo $curl_result | grep -cE "HTTP/[0-9\.]* 200" ) -eq 0 ]; then
              echo "There was a problem with the commit on develop"
              echo $curl_result
              exit 1
         fi

      else
         echo "Version file already changed on develop"
      fi


       echo "--------------------------------------------------------------------------------------------------------------------"

    if [ ! -z "$EGGREPO_PASSWORD$PYPI_PASSWORD" ]; then
    
      if [[ "$GIT_NAME" == "Products.Reportek" ]]; then
	    # base-dr-instance pin lives in requirements.txt;
	    # a release lands on "testing" first, and is promoted to master after it was verified
	    update_plone_constraints eea.docker.reportek.base-dr-instance requirements.txt testing
	#there is no need to check other plones
        exit 0
      fi
      
      # Updating versions.cfg
      #update_plone_config ${KGS_GITNAME} ${KGS_VERSIONS_PATH} master
      #update_plone_config eea.docker.plone src/plone/versions.cfg master
      #update_plone_config eea.docker.plonesaas src/plone/versions.cfg master
      
      #Updating constraints.txt - Nightly release from master
      update_plone_constraints plone-backend constraints.txt master
      update_plone_constraints eea-website-backend constraints.txt master
      update_plone_constraints advisory-board-backend constraints.txt master
      update_plone_constraints clms-backend constraints.txt master
      update_plone_constraints insitu-backend constraints.txt master
      update_plone_constraints fise-backend constraints.txt master
      update_plone_constraints ied-backend constraints.txt master
      update_plone_constraints freshwater-backend constraints.txt master
      update_plone_constraints bise-backend constraints.txt master
      update_plone_constraints marine-backend constraints.txt master
      update_plone_constraints msfd-backend constraints.txt master
	  update_plone_constraints waterhub-backend constraints.txt master
	  
    fi
fi

exec "$@"


