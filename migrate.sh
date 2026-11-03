#!/bin/bash

echo "This script copies an existing Headwind MDM environment to the current folder."
read -e -p "Old Headwind MDM directory: " -i "/opt/hmdm-docker" OLD_DIR
if [ ! -z "$OLD_DIR" ]; then
    mkdir -p ./volumes/hmdm-config
    cp $OLD_DIR/volumes/hmdm-config/ROOT.xml ./volumes/hmdm-config/ROOT.xml
    echo "All data has been migrated"
else
    echo "Migration cancelled"
fi
