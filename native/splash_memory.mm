// Static planning only. Linked against the pinned GhostSplash source in build-splash-planner.sh.
#include "engine/NativeArguments.hpp"
#include "engine/Json.hpp"
#include "model/VisionLoader.hpp"
#include "model/SlotFile.hpp"
#include "model/Runtime.hpp"
#include <iostream>
#import <Foundation/Foundation.h>

using namespace splash;
using namespace splash::engine;

static void estimate(int argc, const char **argv) {
  auto parsed = parseNativeArguments(argc, argv);
  auto &config = parsed.resources;
  const auto context = parsed.maxContext;
  if (auto why = model::kvFormatRefusal(config.model, config.kvFormat)) throw std::runtime_error(*why);
  metal::MetalBackend backend(argv[1]);
  const auto &device = backend.capabilities();
  ops::ExecutionPlans ops(device, config.model.activations(config.int8Activations));
  // readModelFiles uses plannedTarget with released WeightImages. Never loadModel or start a session.
  auto files = readModelFiles(backend, config, std::make_shared<model::SsdReaders>(1));
  const auto vision = model::planVisionLoader(config.modelRoot, config.model);
  const auto visionBytes = vision ? vision->image().bytes : 0;
  auto in = streamedMemoryInputs(config, files, device, ops, context, config.lanes);
  auto states = config.model.stateLayout;
  states.target.format = config.stateFormat;
  states.target.cachedCodes = !config.exactCachedStates;
  auto disk = config.cacheDisk.automatic ? kAutomaticCacheDiskBytes : config.cacheDisk.bytes;
  if (config.persistentCache) disk -= std::min(disk, CacheDirectory::kRepliesBytes);
  const auto staging = disk >= model::SlotFile::slotBytesFor(states.cachedBytes()) ? states.cachedBytes() : 0;
  in.fixedBytes += staging;
  in.tierWritable = staging != 0;
  in.activeLimitBytes = disk;
  const auto result = planStreamedMemory(in);
  if (!result.plan) throw std::runtime_error(result.error);
  const auto &stores = *result.plan;
  const auto &all = files.weights;
  const auto floor = static_cast<uint64_t>(stores.expertFloorShare * double(stores.expertBytes));
  const model::StreamedParts parts{.experts = stores.expertBytes != 0,
    .tableRowBytes = stores.tableBytes ? all.tableRowBytes : 0, .kv = stores.spill.enabled};
  ModelMemoryFootprint weights{
    .targetWeightsBytes = all.loadedBytes - all.draftBytes - visionBytes + (stores.expertBytes ? floor : all.expertBytes) + (stores.tableBytes ? 0 : all.tableBytes),
    .draftWeightsBytes = all.draftBytes, .visionWeightsBytes = visionBytes,
    .runtime = model::plannedRuntimeMemory(config.model, files.geometry, ops, config.kvFormat, config.stateFormat, parts, config.lanes, model::ModelMemoryPlan::plannedWithShardedSelection(context)),
    .stateStagingBytes = staging, .streamedTableBytes = stores.tableBytes,
    .hostHeldBackBytes = stores.expertBytes - floor, .cachedStatesBytes = stores.cachedStatesBytes,
    .restoreStateBytes = states.cachedBytes()};
  ModelMemoryProfile profile{config.model.name, config.model.capabilities.maximumContextTokens, in.kvLayout, weights, config.stateFormat, stores.spill, stores.expertBytes ? in.groupPages : 0, context};
  auto evaluate = [&] { return evaluateEngineMemoryPlan(device, profile, config.maximumMemoryBytes); };
  auto plan = evaluate();
  while (plan.plan && profile.footprint.runtime.holdShardedSelection(context, plan.plan->maximumContextTokens())) plan = evaluate();
  if (!plan.plan) throw std::runtime_error(plan.status.message);
  if (profile.footprint.runtime.joinExperts(plan.plan->breakdown().dynamicBudgetBytes)) {
    auto joined = evaluate();
    if (joined.plan && joined.plan->maximumContextTokens() >= std::min(context, plan.plan->maximumContextTokens()) && joined.plan->runsAsMany(*plan.plan)) plan = std::move(joined);
  }
  plan.plan->noteConcurrentRequests(plan.plan->maximumContextTokens());
  const auto &layout = in.kvLayout;
  const auto floorBlocks = kvWindowFloorBlocks(layout, profile.commandPages);
  json::Writer w;
  w.object([&] {
    w.field("tables", stores.spill.tableBytes).field("scratch", model::ExecutionLimits::speculativeScratchTokens)
     .field("lookup", model::kLookupIndexTokenBytes).field("windowUnit", layout.windowUnitPages())
     .field("windowFloor", floorBlocks).field("requested", context)
     .field("diskBytes", disk).field("stateSlotBytes", in.stateSlotBytes)
     .field("automaticDisk", config.cacheDisk.automatic).key("plan");
    writeJson(w, *plan.plan);
  });
  std::cout << w.str() << std::endl;
}
int main(int argc, const char **argv) {
  @autoreleasepool {
    try { estimate(argc, argv); return 0; }
    catch (const std::exception &e) { std::cerr << e.what() << std::endl; return 1; }
  }
}
