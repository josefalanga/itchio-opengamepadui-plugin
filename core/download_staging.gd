extends RefCounted

## Recovery for butler downloads that can't be resumed.
##
## butler panics ("slice bounds out of range") when it resumes a download from
## a corrupt checkpoint. Clearing the checkpoint and the partial copy lets the
## next Install.Perform start the download from scratch. The queue metadata in
## the same staging folder must stay, or butler fails the retry with
## "Corrupted download info (missing game)".

const CHECKPOINT_PREFIX := "downsource-"
const CHECKPOINT_SUFFIX := "-state.dat"
const PARTIAL_DOWNLOAD_DIR := "install-source"


static func clear_download_state(staging_folder: String, logger: Logger) -> void:
	if staging_folder == "" or not DirAccess.dir_exists_absolute(staging_folder):
		return
	for file_name in DirAccess.get_files_at(staging_folder):
		if file_name.begins_with(CHECKPOINT_PREFIX) and file_name.ends_with(CHECKPOINT_SUFFIX):
			DirAccess.remove_absolute("/".join([staging_folder, file_name]))
			logger.info("Removed corrupt download checkpoint: " + file_name)
	var partial_download_path := "/".join([staging_folder, PARTIAL_DOWNLOAD_DIR])
	if DirAccess.dir_exists_absolute(partial_download_path):
		_remove_dir_contents(partial_download_path)
		logger.info("Cleared the partial download in " + partial_download_path)


static func _remove_dir_contents(path: String) -> void:
	for dir_name in DirAccess.get_directories_at(path):
		var child_dir := "/".join([path, dir_name])
		_remove_dir_contents(child_dir)
		DirAccess.remove_absolute(child_dir)
	for file_name in DirAccess.get_files_at(path):
		DirAccess.remove_absolute("/".join([path, file_name]))
