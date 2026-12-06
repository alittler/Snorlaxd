# FileBot AMC Suite — System Directory (`.filebot-sort`)

This directory contains internal logs, tracking lists, configuration files, and utility backups generated and used by the **FileBot AMC Interactive Terminal Sorting Wizard**.

---

## 📁 File Manifest

* **`config.env`**  
  The main configuration file storing directory paths, media server tokens (`PLEX_TOKEN`, `JELLYFIN_API_KEY`), server endpoints (`PLEX_PORT`, `JELLYFIN_PORT`), TMDb API keys, notification email destinations, and Gmail SMTP authentication credentials.
* **`.config_md5`**  
  Internal hash cache file tracking real-time updates to `config.env`. Whenever a modification is saved, an updated encrypted backup vault is automatically emailed to the configured recipient.
* **`filebot-sort_exclude.txt`**  
  FileBot’s internal history and exclude list preventing already-sorted media files from being processed twice.
* **`filebot-sort.log`**  
  The active log file recording all past FileBot sorting executions, matches, and error outputs.
* **`filebot-sort-sub-targets.txt`**  
  A temporary staging file listing video paths of foreign-language movies identified for subtitle downloading.
* **`filebot-sort-subtitle-audit.txt`**  
  A detailed audit report listing all non-English movies detected, their original languages, TMDb IDs, and associated file paths.
* **`filebot-sort-undo_renames.sh`**  
  An automatically generated shell script that can reverse movie folder renaming and TMDb tagging operations if needed.

---

## 🛠️ Management & Maintenance
* To reconfigure paths, notification emails, or server ports, edit the **`config.env`** file directly or select **[05] Edit Config** in the wizard menu.
* Modifying and saving **`config.env`** automatically triggers an encrypted dual config email backup (`config-view.txt` & `config.env.gpg`) dispatched to `NOTIFICATION_EMAIL`.
* To rollback a folder rename operation, execute the undo script located in this folder or generated in the script backup directory.
