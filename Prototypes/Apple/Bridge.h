#include <stdint.h>

int32_t VeluneProbePacketStack(void);
int32_t VeluneRuntimeStart(const char *content, int32_t length, const char *directory, const char *outbound, uint64_t *output);
typedef void (*VeluneStartupCallback)(void *, int32_t);
typedef void (*VeluneTraceCallback)(void *, const char *);
int32_t VeluneRuntimeStartObserved(const char *content, int32_t length, const char *directory, const char *outbound, uint64_t *output, VeluneStartupCallback callback, void *context);
int32_t VeluneRuntimeStartTraced(const char *content, int32_t length, const char *directory, const char *outbound, uint64_t *output, VeluneStartupCallback callback, VeluneTraceCallback traceCallback, void *context);
int32_t VeluneLocalProxyStart(const char *content, int32_t length, const char *directory, uint64_t *output, int32_t *port);
int32_t VeluneLocalProxyStartWithOptions(const char *content, int32_t length, const char *directory, int32_t requestedPort, int32_t allowLAN, uint64_t *output, int32_t *port);
int32_t VeluneNativeTunStart(const char *content, int32_t length, const char *directory, const char *optionsJSON, int32_t optionsLength, uint64_t *output, char *deviceOut, int32_t deviceCapacity, int32_t *boundPortOut, char *errorOut, int32_t errorCapacity);
int32_t VeluneNativeTunSetEnabled(uint64_t handle, int32_t enabled, const char *optionsJSON, int32_t optionsLength, char *deviceOut, int32_t deviceCapacity, int32_t *boundPortOut, char *errorOut, int32_t errorCapacity);
int32_t VeluneRuntimeStop(uint64_t handle);
int32_t VeluneRuntimePush(uint64_t handle, const char *packet, int32_t length);
int32_t VeluneRuntimePull(uint64_t handle, char *buffer, int32_t capacity, int32_t timeoutMilliseconds);
int32_t VeluneRuntimePullBatch(uint64_t handle, char *buffer, int32_t capacity, int32_t *lengths, int32_t maxPackets, int32_t timeoutMilliseconds);

int32_t VeluneRuntimeDNSReady(uint64_t handle);
int32_t VeluneRuntimeIPv6Enabled(uint64_t handle);
int32_t VeluneRuntimeNetworkDiag(uint64_t handle, char *buffer, int32_t capacity);
int32_t VeluneRuntimeGoroutineSummary(uint64_t handle, char *buffer, int32_t capacity);
int32_t VeluneRuntimeMemoryStats(uint64_t handle, uint64_t *heapAlloc, uint64_t *heapInuse, uint64_t *heapUnreleased, int32_t *goroutines, int32_t *activeConnections);
int32_t VeluneRuntimeSetInterface(uint64_t handle, const char *outbound);
int32_t VeluneRuntimeSetSuspended(uint64_t handle, int32_t suspended);
void VeluneTrimMemory(int32_t aggressive);
void VeluneReleaseIdleMemory(void);

int32_t VeluneValidateConfiguration(const char *content, int32_t length, const char *directory);

int32_t VelunePlanResources(const char *content, int32_t length, char *output, int32_t capacity);
int32_t VelunePlanResourcesWithInputs(const char *content, int32_t length, const char *directory, char *output, int32_t capacity);
int32_t VeluneCompileResources(const char *content, int32_t length, const char *directory, char *output, int32_t capacity);
int32_t VeluneCompileResourcesForTarget(const char *content, int32_t length, const char *directory, const char *target, char *output, int32_t capacity, char *reportOutput, int32_t reportCapacity, int32_t *reportLength);
int32_t VeluneCompileResourcesWithOptions(const char *content, int32_t length, const char *directory, const char *target, const char *optionsJSON, int32_t optionsLength, char *output, int32_t capacity, char *reportOutput, int32_t reportCapacity, int32_t *reportLength);
int32_t VeluneLastResourceDiagnostic(char *output, int32_t capacity);

int32_t VeluneRuntimeCommand(uint64_t handle, const char *content, int32_t length, char *output, int32_t capacity);

int32_t VeluneBuildNodeCatalog(const char *content, int32_t length, const char *directory, char *output, int32_t capacity);

int32_t VeluneDescribeResources(const char *source, int32_t sourceLength, const char *compiled, int32_t compiledLength, char *output, int32_t capacity);

int32_t VeluneReadResourceRules(const char *compiled, int32_t length, const char *request, int32_t requestLength, char *output, int32_t capacity);

int32_t VeluneExplainConfigurationFailure(const char *content, int32_t length, char *output, int32_t capacity);

int32_t VeluneConvertNodeURIs(const char *content, int32_t length, const char *directory, char *output, int32_t capacity);
