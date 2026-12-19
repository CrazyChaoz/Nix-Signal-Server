/*
 * Self-hosting add-on for Signal-Server (not part of upstream).
 * SPDX-License-Identifier: AGPL-3.0-only
 */

package org.whispersystems.textsecuregcm.configuration;

import com.fasterxml.jackson.annotation.JsonProperty;
import com.fasterxml.jackson.annotation.JsonTypeName;
import jakarta.validation.constraints.NotBlank;
import java.net.URI;
import java.util.concurrent.atomic.AtomicBoolean;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.whispersystems.textsecuregcm.storage.DynamoDbExtension;
import org.whispersystems.textsecuregcm.storage.DynamoDbExtensionSchema;
import software.amazon.awssdk.auth.credentials.AwsCredentialsProvider;
import software.amazon.awssdk.core.client.config.ClientOverrideConfiguration;
import software.amazon.awssdk.metrics.MetricPublisher;
import software.amazon.awssdk.regions.Region;
import software.amazon.awssdk.services.dynamodb.DynamoDbAsyncClient;
import software.amazon.awssdk.services.dynamodb.DynamoDbClient;
import software.amazon.awssdk.services.dynamodb.model.CreateTableRequest;
import software.amazon.awssdk.services.dynamodb.model.KeySchemaElement;
import software.amazon.awssdk.services.dynamodb.model.KeyType;
import software.amazon.awssdk.services.dynamodb.model.ProvisionedThroughput;
import software.amazon.awssdk.services.dynamodb.model.ResourceInUseException;

/**
 * A DynamoDB client factory for self-hosted deployments that talk to an S3/DynamoDB-compatible endpoint which is
 * <em>not</em> AWS (e.g. DynamoDB Local running with a persistent {@code -dbPath}).
 * <p>
 * Unlike upstream's {@code local} factory, this one
 * <ul>
 *   <li>does not start a Testcontainers/Docker container,</li>
 *   <li>creates any missing tables on startup but never deletes or recreates existing ones, so data persists
 *   across restarts.</li>
 * </ul>
 * Table definitions are taken from upstream's {@link DynamoDbExtensionSchema}, so table names in the server
 * configuration must match the names defined there (the {@code *_test} names).
 */
@JsonTypeName("selfhost")
public class SelfHostedDynamoDbFactory implements DynamoDbClientFactory {

  private static final Logger log = LoggerFactory.getLogger(SelfHostedDynamoDbFactory.class);

  private static final ProvisionedThroughput THROUGHPUT = ProvisionedThroughput.builder()
      .readCapacityUnits(20L)
      .writeCapacityUnits(20L)
      .build();

  @JsonProperty
  @NotBlank
  private String endpoint = "http://127.0.0.1:8000";

  @JsonProperty
  @NotBlank
  private String region = "local";

  @JsonProperty
  private boolean createTables = true;

  private final AtomicBoolean tablesCreated = new AtomicBoolean(false);

  @Override
  public DynamoDbClient buildSyncClient(final AwsCredentialsProvider awsCredentialsProvider,
      final MetricPublisher metricPublisher) {

    final DynamoDbClient client = DynamoDbClient.builder()
        .endpointOverride(URI.create(endpoint))
        .region(Region.of(region))
        .credentialsProvider(awsCredentialsProvider)
        .overrideConfiguration(ClientOverrideConfiguration.builder().addMetricPublisher(metricPublisher).build())
        .build();

    createTablesIfNecessary(client);
    return client;
  }

  @Override
  public DynamoDbAsyncClient buildAsyncClient(final AwsCredentialsProvider awsCredentialsProvider,
      final MetricPublisher metricPublisher) {

    if (createTables && !tablesCreated.get()) {
      // Make sure tables exist even if the async client happens to be built first
      try (final DynamoDbClient syncClient = DynamoDbClient.builder()
          .endpointOverride(URI.create(endpoint))
          .region(Region.of(region))
          .credentialsProvider(awsCredentialsProvider)
          .build()) {
        createTablesIfNecessary(syncClient);
      }
    }

    return DynamoDbAsyncClient.builder()
        .endpointOverride(URI.create(endpoint))
        .region(Region.of(region))
        .credentialsProvider(awsCredentialsProvider)
        .overrideConfiguration(ClientOverrideConfiguration.builder().addMetricPublisher(metricPublisher).build())
        .build();
  }

  private synchronized void createTablesIfNecessary(final DynamoDbClient client) {
    if (!createTables || tablesCreated.get()) {
      return;
    }

    int created = 0;
    for (final DynamoDbExtension.TableSchema schema : DynamoDbExtensionSchema.Tables.values()) {
      final KeySchemaElement[] keySchema = schema.rangeKeyName() == null
          ? new KeySchemaElement[]{
              KeySchemaElement.builder().attributeName(schema.hashKeyName()).keyType(KeyType.HASH).build()}
          : new KeySchemaElement[]{
              KeySchemaElement.builder().attributeName(schema.hashKeyName()).keyType(KeyType.HASH).build(),
              KeySchemaElement.builder().attributeName(schema.rangeKeyName()).keyType(KeyType.RANGE).build()};

      final CreateTableRequest request = CreateTableRequest.builder()
          .tableName(schema.tableName())
          .keySchema(keySchema)
          .attributeDefinitions(schema.attributeDefinitions().isEmpty() ? null : schema.attributeDefinitions())
          .globalSecondaryIndexes(schema.globalSecondaryIndexes().isEmpty() ? null : schema.globalSecondaryIndexes())
          .localSecondaryIndexes(schema.localSecondaryIndexes().isEmpty() ? null : schema.localSecondaryIndexes())
          .provisionedThroughput(THROUGHPUT)
          .build();

      try {
        client.createTable(request);
        created++;
      } catch (final ResourceInUseException ignored) {
        // Table already exists; keep its data
      }
    }

    log.info("DynamoDB tables ready at {} ({} newly created)", endpoint, created);
    tablesCreated.set(true);
  }
}
