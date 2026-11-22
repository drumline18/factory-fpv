#if WITH_EDITOR && WITH_DEV_AUTOMATION_TESTS
#include "Interfaces/IPluginManager.h"
#include "Misc/AutomationTest.h"
#include "ModLoading/ModLoadingLibrary.h"
#include "PluginDescriptor.h"

IMPLEMENT_SIMPLE_AUTOMATION_TEST(FFactoryFPVTargetCompatibilityTest,
    "FactoryFPV.Release.TargetCompatibility",
    EAutomationTestFlags::EditorContext | EAutomationTestFlags::EngineFilter)

bool FFactoryFPVTargetCompatibilityTest::RunTest(const FString&) {
    const TSharedPtr<IPlugin> Plugin = IPluginManager::Get().FindPlugin(TEXT("FactoryFPV"));
    if (!TestTrue(TEXT("Factory FPV descriptor is registered"), Plugin.IsValid())) return false;

    const FPluginDescriptor& Descriptor = Plugin->GetDescriptor();
    if (!TestTrue(TEXT("The registered descriptor has its source JSON"), Descriptor.CachedJson.IsValid())) return false;

    FSMLPluginDescriptorMetadata Metadata{};
    Metadata.SetupDefaults(Descriptor);
    Metadata.Load(Plugin->GetName(), Descriptor.CachedJson);

    TestTrue(TEXT("SML accepts the qualified game changelist"), Metadata.GameVersion.Matches(FVersion(520140, 0, 0)));
    TestFalse(TEXT("SML refuses the preceding changelist"), Metadata.GameVersion.Matches(FVersion(520139, 0, 0)));
    TestTrue(TEXT("SML accepts a later changelist"), Metadata.GameVersion.Matches(FVersion(520141, 0, 0)));
    TestFalse(TEXT("SML refuses the earlier qualified 1.2.4.1 release"), Metadata.GameVersion.Matches(FVersion(513885, 0, 0)));
    TestTrue(TEXT("The minimum permits a later version component"), Metadata.GameVersion.Matches(FVersion(520140, 0, 1)));

    const FVersionRange* SMLDependency = Metadata.DependenciesVersions.Find(TEXT("SML"));
    if (!TestNotNull(TEXT("The SML dependency declares a valid version constraint"), SMLDependency)) return false;

    FVersion Prerelease(3, 12, 1);
    Prerelease.PreRelease = TEXT("preview.1");
    TestTrue(TEXT("The dependency accepts the qualified SML release"), SMLDependency->Matches(FVersion(3, 12, 1)));
    TestTrue(TEXT("The dependency accepts the next stable SML patch"), SMLDependency->Matches(FVersion(3, 12, 2)));
    TestFalse(TEXT("The dependency refuses the preceding stable patch"), SMLDependency->Matches(FVersion(3, 12, 0)));
    TestTrue(TEXT("The dependency accepts the next stable minor series"), SMLDependency->Matches(FVersion(3, 13, 0)));
    TestFalse(TEXT("The dependency refuses the next major series"), SMLDependency->Matches(FVersion(4, 0, 0)));
    TestFalse(TEXT("The dependency refuses a prerelease of the same SML version"), SMLDependency->Matches(Prerelease));
    return true;
}
#endif
