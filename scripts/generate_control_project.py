#!/usr/bin/env python3
"""Generate a standalone unsigned XCUITest runner for physical Photos UI tests."""
from pathlib import Path
import argparse,runpy,xml.etree.ElementTree as ET
ROOT=Path(__file__).resolve().parent.parent
g=runpy.run_path(str(ROOT/'scripts/generate_project.py'));g['objects'].clear()
add,ident,ref,build,phase,configs=[g[k] for k in ['add','ident','file_reference','phase_file','phase','configurations']]
source=ref('DeviceUITests/PaletteDeviceUITests.swift','sourcecode.swift')
product=add('control:product','PBXFileReference',explicitFileType='wrapper.cfbundle',path='PaletteDeviceUITests.xctest',sourceTree='BUILT_PRODUCTS_DIR')
sources=add('control:sources','PBXGroup',children=[source],sourceTree='<group>',name='DeviceUITests')
products=add('control:products','PBXGroup',children=[product],sourceTree='<group>',name='Products')
main=add('control:main','PBXGroup',children=[sources,products],sourceTree='<group>')
settings={'IPHONEOS_DEPLOYMENT_TARGET':'17.0','SDKROOT':'iphoneos','SWIFT_VERSION':'5.0','CLANG_ENABLE_MODULES':'YES','TARGETED_DEVICE_FAMILY':'1','CODE_SIGN_STYLE':'Automatic','SUPPORTED_PLATFORMS':'iphoneos iphonesimulator','SWIFT_STRICT_CONCURRENCY':'minimal'}
project_configs=configs('control:project',settings,{'SWIFT_OPTIMIZATION_LEVEL':'-Onone','DEBUG_INFORMATION_FORMAT':'dwarf'},{'SWIFT_OPTIMIZATION_LEVEL':'-O'})
target_configs=configs('control:target',{'PRODUCT_BUNDLE_IDENTIFIER':'local.palettecamera.control','PRODUCT_NAME':'PaletteDeviceUITests','GENERATE_INFOPLIST_FILE':'YES','LD_RUNPATH_SEARCH_PATHS':['$(inherited)','@executable_path/Frameworks','@loader_path/Frameworks'],'TEST_TARGET_NAME':'','SKIP_INSTALL':'YES'})
target=add('control:target','PBXNativeTarget',buildConfigurationList=target_configs,buildPhases=[phase('control:sources','PBXSourcesBuildPhase',[build('control:swift',source)]),phase('control:frameworks','PBXFrameworksBuildPhase',[])],buildRules=[],dependencies=[],name='PaletteDeviceUITests',productName='PaletteDeviceUITests',productReference=product,productType='com.apple.product-type.bundle.ui-testing')
project=add('control:project','PBXProject',attributes={'LastUpgradeCheck':'1640','TargetAttributes':{target:{'CreatedOnToolsVersion':'16.4'}}},buildConfigurationList=project_configs,compatibilityVersion='Xcode 14.0',developmentRegion='zh_CN',hasScannedForEncodings=0,knownRegions=['zh_CN','en','Base'],mainGroup=main,productRefGroup=products,projectDirPath='',projectRoot='',targets=[target])
doc={'archiveVersion':1,'classes':{},'objectVersion':56,'objects':g['objects'],'rootObject':project}
scheme=ET.Element('Scheme',LastUpgradeVersion='1640',version='1.3')
def reference(parent):ET.SubElement(parent,'BuildableReference',BuildableIdentifier='primary',BlueprintIdentifier=target,BuildableName='PaletteDeviceUITests.xctest',BlueprintName='PaletteDeviceUITests',ReferencedContainer='container:PaletteControl.xcodeproj')
action=ET.SubElement(scheme,'BuildAction',parallelizeBuildables='YES',buildImplicitDependencies='YES');entries=ET.SubElement(action,'BuildActionEntries');entry=ET.SubElement(entries,'BuildActionEntry',buildForTesting='YES',buildForRunning='NO',buildForProfiling='NO',buildForArchiving='NO',buildForAnalyzing='YES');reference(entry)
test=ET.SubElement(scheme,'TestAction',buildConfiguration='Debug',selectedDebuggerIdentifier='Xcode.DebuggerFoundation.Debugger.LLDB',selectedLauncherIdentifier='Xcode.IDEFoundation.Launcher.LLDB',shouldUseLaunchSchemeArgsEnv='YES');testables=ET.SubElement(test,'Testables');reference(ET.SubElement(testables,'TestableReference',skipped='NO',parallelizable='NO'))
ET.SubElement(scheme,'AnalyzeAction',buildConfiguration='Debug');ET.SubElement(scheme,'ArchiveAction',buildConfiguration='Release',revealArchiveInOrganizer='YES')
files={'PaletteControl.xcodeproj/project.pbxproj':'// !$*UTF8*$!\n'+g['serialize'](doc)+'\n','PaletteControl.xcodeproj/xcshareddata/xcschemes/PaletteDeviceUITests.xcscheme':ET.tostring(scheme,encoding='unicode')+'\n'}
parser=argparse.ArgumentParser();parser.add_argument('--check',action='store_true');args=parser.parse_args()
for name,data in files.items():
 p=ROOT/name
 if args.check:assert p.read_text(encoding='utf-8')==data,'Stale control project: '+name
 else:p.parent.mkdir(parents=True,exist_ok=True);p.write_text(data,encoding='utf-8',newline='\n')
print('Control project verified' if args.check else 'Generated Photos control test runner')
