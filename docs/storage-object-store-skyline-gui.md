# Object Store Management using the Skyline GUI

## Goal

Use the `Skyline` GUI to perform operations on your object store.

## Prerequisites

Ensure you have access to your OpenStack Skyline GUI.

## Documentation

### Create an object container

Create the container named "flex-container01":

- Navigate to Storage > Object Storage using the left-hand menu.
- Using the right-hand section, you can now click Create Container.

![Skyline GUI NAV](assets/images/storage-object-store-skyline-gui-01-navigate.png)

- Enter the name for your container in the resulting dialog box. Please note that the container name cannot be changed once created. If you need a different name, you'll need to create another container. If you'd like the container to be made Public, you can switch the slider on here.

- To enable versioning at creation, turn on **Object Versioning**.

![Create Container dialog with Object Versioning](assets/images/storage-object-store-skyline-gui-02-create-dialog.png)

- Click OK.

If you'd like to make the container public after it's created:

- Navigate to Storage > Object Storage using the left-hand menu.
- Using the right-hand section, under the Action heading, click Update.
- Switch the slider on or off here.
- Click OK.

View the container's detail:

- Navigate to Storage > Object Storage using the left-hand menu.
- Using the right-hand section, under the Detail Info heading, click Detail Info.
- Click somewhere else on the page to dismiss the Detail Info box.

### Manage object versioning

Skyline shows versioning controls when Swift supports object versioning in the selected region. The **Versioning** column in the container list shows the current state. For API examples, see [Swift object versioning](openstack-object-storage-swift.md#object-versioning).

- **Enabled** — Swift creates a new version whenever an object is overwritten at the same object path. Previous versions remain available for listing, downloading, and restoring.
- **Suspended** — New uploads are not versioned. Existing versions remain available and continue to count toward storage usage.
- **Disabled** — Object versioning has never been enabled on the container.
- **Legacy** — The container uses the older archive-container-based versioning mechanism rather than the current object versioning mechanism.

For an existing container, go to **Storage > Object Storage**. On the container's row, choose **More > Manage Versioning**. Turn **Object Versioning** on to enable or resume it, or turn it off to suspend it. Click **OK**. **Manage Versioning** is unavailable for legacy containers and container sync sources.

![Container list with versioning states](assets/images/storage-object-store-skyline-gui-03-container-list.png)

![Manage Versioning dialog](assets/images/storage-object-store-skyline-gui-06-manage-versioning.png)

#### View, download, or restore a version

1. From **Storage > Object Storage**, open an **Enabled** or **Suspended** container.
2. Find the object and click **Versions** on its row. The panel shows the date, size, and version ID. **Current** identifies the version in use, **Deleted** identifies a delete marker, and **Pre-versioning** identifies a row with a `null` version ID. Select **Load More** when the panel offers it.

    ![Object list with Show deleted and Versions controls](assets/images/storage-object-store-skyline-gui-05-file-list.png)

3. Open **Actions** on a version row and choose one of the following options.

    - **Download** saves that version of the file.
    - **Restore** makes the selected version current and keeps newer versions in history. Click **Confirm**.
    - **Restore as new version** copies the selected version into a new current version when versioning is enabled. The copy uses additional storage. This action is unavailable for Swift large objects. Click **Confirm**.

![Versions panel with Actions](assets/images/storage-object-store-skyline-gui-07-versions.png)

#### Restore a deleted object

When versioning is enabled, **Delete** on the object row writes a delete marker and hides the object from the normal list. While versioning is suspended, deleting unversioned data is permanent.

1. Open the container and turn on **Show deleted**.
2. Click **Restore** on the deleted object's row, then click **Confirm**. Skyline makes the newest recoverable version current and keeps the delete marker in history.
3. To choose an earlier version, click **Versions** on the deleted object's row and use **Actions > Restore** on the version you want.

![Deleted objects with Restore actions](assets/images/storage-object-store-skyline-gui-08-show-deleted.png)

#### Permanently delete object versions

- To remove one version, open **Versions**, choose **Delete version** on the version row or in its **Actions** menu, and click **Confirm**. For the current version, choose **Delete and make the previous version current** if a recoverable version is available, or **Delete only (object will appear deleted)**.
- To remove the object and its entire history, click **Delete all versions** in the **Versions** panel, type the object name shown in the dialog, and click **Delete all versions** again. This permanently removes every version, including delete markers.

### Upload a file to the container

Upload a file to the container:

- Navigate to Storage > Object Storage using the left-hand menu.
- Using the right-hand section, under the Name heading, click on your container's name.
- Click Upload File

![Upload File](assets/images/storage-object-store-skyline-gui-04-in-container.png)

- Using your file chooser, navigate and select a file.
- Click OK. Depending on the size of your file, you may see a progress bar, while your file is uploaded.

!!! Note

    Note that at this time, the Skyline GUI cannot upload entire folders.

To accomplish this you can use either the [openstack client](storage-object-store-openstack-cli.md) or the [swift client](storage-object-store-swift-cli.md).

### Downloading files
When the container is public, you can access each file using a specific URL, made up of your region's endpoint, the name of your container, the prefix (if any) of your object, and finally, the object name.
``` shell
<REGIONAL_ENDPOINT>/storage/container/detail/flex-container01/example.rtf
```

Download a single file from the container:

- Navigate to Storage > Object Storage using the left-hand menu.
- Using the right-hand section, under the Name heading, click on your container's name.
- Locate the file you wish to download.
- On the far right, click More, then Download File.
- Click Confirm.

### Deleting objects

- Navigate to Storage > Object Storage using the left-hand menu.
- Using the right-hand section, under the Name heading, click on your container's name.
- Locate the file you wish to delete.
- Click Delete.
- Click Confirm.

### Deleting containers

1. Go to **Storage > Object Storage** and find the container.
2. Choose **More > Delete**, then click **Confirm**.
3. If Skyline asks you to confirm the removal of stored versions, review the summary, type the container name, and click **Delete versions and container**. Skyline suspends versioning and permanently deletes the container and every version, including current objects and delete markers.

![Delete container with versions dialog](assets/images/storage-object-store-skyline-gui-09-delete-versioned-container.png)

For containers with more than 1,000 versions, follow the [Swift object versioning API instructions](https://docs.openstack.org/swift/latest/middleware.html#object-versioning-api) and use the CLI workflow shown in Skyline. For a non-versioned container, empty it before deleting it. You can also use the [OpenStack client](storage-object-store-openstack-cli.md) or the [Swift client](storage-object-store-swift-cli.md).

### Setting and removing object expiration
At this time, setting and removing object expiration can be done using the the [swift client](storage-object-store-swift-cli.md).

## Additional documentation

Additional documentation can be found at the official skyline site, on the Openstack Documentation Site.
[Openstack Skyline Console documentation](https://docs.openstack.org/skyline-console/)
