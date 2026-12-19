/*
 * Self-hosting add-on for Signal storage-service (not part of upstream).
 * SPDX-License-Identifier: AGPL-3.0-only
 */

package org.signal.storageservice.configuration;

import com.fasterxml.jackson.annotation.JsonProperty;
import com.fasterxml.jackson.annotation.JsonTypeName;
import com.google.cloud.bigtable.admin.v2.BigtableTableAdminClient;
import com.google.cloud.bigtable.admin.v2.BigtableTableAdminSettings;
import com.google.cloud.bigtable.admin.v2.models.CreateTableRequest;
import com.google.cloud.bigtable.data.v2.BigtableDataClient;
import com.google.cloud.bigtable.data.v2.BigtableDataSettings;
import jakarta.validation.constraints.NotEmpty;
import jakarta.validation.constraints.Positive;
import java.io.IOException;
import java.util.Map;
import org.signal.storageservice.storage.GroupLogTable;
import org.signal.storageservice.storage.GroupsTable;
import org.signal.storageservice.storage.StorageItemsTable;
import org.signal.storageservice.storage.StorageManifestsTable;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/// Connects to an already-running Bigtable-compatible emulator (e.g. the persistent, sqlite-backed `little_bigtable`)
/// instead of Google Cloud. Missing tables are created on startup; existing tables (and their data) are left alone.
@JsonTypeName("selfhost")
public class SelfHostedBigTableConfiguration extends BigTableConfiguration {

  private static final Logger log = LoggerFactory.getLogger(SelfHostedBigTableConfiguration.class);

  @JsonProperty
  @NotEmpty
  private String emulatorHost = "127.0.0.1";

  @JsonProperty
  @Positive
  private int emulatorPort = 9000;

  @Override
  public BigtableDataClient buildDataClient() throws IOException {
    try (final BigtableTableAdminClient admin = BigtableTableAdminClient.create(
        BigtableTableAdminSettings.newBuilderForEmulator(emulatorHost, emulatorPort)
            .setProjectId(getProjectId())
            .setInstanceId(getInstanceId())
            .build())) {

      int created = 0;
      for (final Map.Entry<String, String> table : Map.of(
          getContactManifestsTableId(), StorageManifestsTable.FAMILY,
          getContactsTableId(), StorageItemsTable.FAMILY,
          getGroupsTableId(), GroupsTable.FAMILY,
          getGroupLogsTableId(), GroupLogTable.FAMILY).entrySet()) {

        if (!admin.exists(table.getKey())) {
          admin.createTable(CreateTableRequest.of(table.getKey()).addFamily(table.getValue()));
          created++;
        }
      }
      log.info("Bigtable tables ready at {}:{} ({} newly created)", emulatorHost, emulatorPort, created);
    }

    return BigtableDataClient.create(BigtableDataSettings.newBuilderForEmulator(emulatorHost, emulatorPort)
        .setProjectId(getProjectId())
        .setInstanceId(getInstanceId())
        .build());
  }
}
