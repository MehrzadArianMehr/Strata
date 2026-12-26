/// The apps Strata recognises, best known first in each section. The first line
/// with a type wins unless `starts` tells the files apart.
///
/// name | maker | types (.file /package) | bundle IDs | options
let catalogText = """
# Music
Logic Pro | Apple | /logicx .logicx /logic | com.apple.logic10 | reader: logic | skip: Freeze Files.nosync; Undo Data.nosync; Project File Backups | inside: Undo Data.nosync; Project File Backups; Freeze Files.nosync; Freeze Files; Autosave; DisplayState.plist; DisplayStateArchive
GarageBand | Apple | /band .band | com.apple.garageband10 | reader: logic | inside: Undo Data.nosync; Project File Backups; Freeze Files.nosync; Freeze Files; Autosave; DisplayState.plist; DisplayStateArchive; Output; Previews
Ableton Live | Ableton | .als | com.ableton.live | reader: ableton | skip: Backup; Ableton Project Info
FL Studio | Image-Line | .flp | com.image-line.flstudio | reader: flstudio
Pro Tools | Avid | .ptx .ptf .pts | com.avid.ProTools | reader: protools | starts: 0x0330303130313131313030313031303131 | skip: Session File Backups; Bounced Files
Cubase | Steinberg | .cpr | com.steinberg.cubase14 com.steinberg.cubase13 | reader: cubase | skip: Auto Saves
Nuendo | Steinberg | .npr | | reader: cubase | skip: Auto Saves
REAPER | Cockos | .rpp | com.cockos.reaper | reader: reaper
Studio One | PreSonus | .song .project | com.presonus.studioone2 | reader: studioone | starts: 0x504b0304
Bitwig Studio | Bitwig | .bwproject | com.bitwig.studio | reader: bitwig | skip: auto-backups; auto-backup
Audacity | Muse Group | .aup3 .aup4 .aup | org.audacityteam.audacity org.audacityteam.audacity4 | reader: audacity
Adobe Audition | Adobe | .sesx .ses | | reader: audition
Reason | Reason Studios | .reason .rns | com.reasonstudios.reason com.propellerheads.reason | reader: reason
MuseScore Studio | Muse Group | .mscz .mscx | org.musescore.MuseScore | reader: musescore | skip: .mscbackup
Sibelius | Avid | .sib | com.avid.Sibelius | reader: sibelius
Dorico | Steinberg | .dorico | com.steinberg.dorico6 | reader: dorico
Finale | MakeMusic | .musx .mus | com.makemusic.Finale27 | reader: finale
Guitar Pro | Arobas Music | .gp .gpx .gp5 .gp4 .gp3 | com.arobas-music.guitarpro | reader: guitarpro | starts: 0x504b0304; BCFZ; BCFS; 0x1846494348494552
Max | Cycling '74 | .maxpat .maxhelp .amxd .maxproj | com.cycling74.Max | reader: max
MainStage | Apple | /concert .concert | com.apple.mainstage3 | inside: Undo Data.nosync; Project File Backups
Digital Performer | MOTU | .dpdoc /dpdoc | com.motu.digitalperformer | skip: Audio Cache; Autosaves; Analysis Files
LUNA | Universal Audio | /luna .luna | com.uaudio.luna
Waveform | Tracktion | .tracktionedit .tracktion | | reader: waveform
Cakewalk Sonar | BandLab | .cwp .wrk .cwb .bun |
LMMS | LMMS | .mmp .mmpz | io.lmms | reader: lmms
Ardour | Ardour | .ardour | org.ardour.Ardour | reader: ardour
Mixbus | Harrison Audio | .ardour | | reader: ardour
Renoise | Renoise | .xrns | com.renoise.renoise | reader: renoise
Akai MPC | Akai Professional | .xpj | | reader: mpc
Maschine | Native Instruments | .mxprj |
DAWproject | Bitwig and PreSonus | .dawproject | | reader: dawproject
Hydrogen | Hydrogen | .h2song | | reader: hydrogen
VCV Rack | VCV | .vcv | com.vcvrack.rack2 | reader: vcvrack
QLab | Figure 53 | .qlab5 .qlab4 | com.figure53.QLab.5
Melodyne | Celemony | .mpd | com.celemony.melodyne
iZotope RX | iZotope | .rxdoc |
SpectraLayers | Steinberg | .slp |
WaveLab | Steinberg | .mon |
Samplitude | Boris FX | .vip |
Sequoia | Boris FX | .vip |
ACID Pro | Magix | .acd |
Sound Forge | Boris FX | .frg |
Music Maker | Magix | .mmm |
Mixcraft | Acoustica | .mx10 .mx9 .mx8 |
n-Track Studio | n-Track Software | .sng .sgw |
MixPad | NCH Software | .mpdp |
Zrythm | Zrythm | .zpj |
MuLab | MuTools | .muproject |
Podium | Zynewave | .pod |
Serato Studio | Serato | .ssp |
Giada | Monocasual | .gptc |
MAGDA | Conceptual Machines | .mgd |
Bespoke Synth | Ryan Challinor | .bsk | com.ryanchallinor.bespokesynth
Helio | Peter Rudenko | .helio | fm.helio
Pyramix | Merging Technologies | .pmx |
Hindenburg Pro | Hindenburg Systems | .nhsx | com.hindenburg.hindenburgpro
TuxGuitar | TuxGuitar | .tg | app.tuxguitar
Power Tab Editor | Power Tab | .pt2 .ptb |
LilyPond | LilyPond | .ly .ily | org.frescobaldi.frescobaldi
Notion Music | PreSonus | .notion |
capella | capella-software | .capx |
Band-in-a-Box | PG Music | .sgu .mgu |
SunVox | WarmPlace | .sunvox | nightradio.SunVox
MilkyTracker | MilkyTracker | .xm | com.Titan.MilkyTracker
OpenMPT | OpenMPT | .mptm .it .s3m .xm |
Furnace | tildearrow | .fur | org.tildearrow.furnace
DefleMask | Delek | .dmf |
FamiStudio | BleuBleu | .fms | com.BleuBleu.FamiStudio
FamiTracker | jsr | .ftm | | starts: FamiTracker Module; Dn-FamiTracker Module
Bosca Ceoil Blue | Yuri Sizov | .ceol |
Note Block Studio | OpenNBS | .nbs |
Synthesizer V Studio | Dreamtonics | .svp |
VOCALOID | Yamaha | .vpr .vsqx |
OpenUtau | OpenUtau | .ustx |
UTAU | Ameya/Ayame | .ust |
Pure Data | Miller Puckette | .pd | info.puredata.pd.pd-gui org.puredata.pd.pd-gui
plugdata | Timothy Schoen | .pd | com.PlugData.PlugDataStandalone
SuperCollider | SuperCollider | .scd | net.sourceforge.supercollider
Gig Performer | Deskew Technologies | .gig | com.gigperformer.GigPerformer
VST Live | Steinberg | .vlprj |
Reaktor | Native Instruments | .ens |
# Video and motion
Adobe Premiere Pro | Adobe | .prproj | com.adobe.PremierePro.26 | reader: premiere | skip: Adobe Premiere Pro Auto-Save; Adobe Premiere Pro Video Previews; Adobe Premiere Pro Audio Previews
Adobe Premiere Elements | Adobe | .prel |  | skip: Adobe Premiere Elements Auto-Save; Adobe Premiere Elements Preview Files
Final Cut Pro | Apple | /fcpbundle | com.apple.FinalCut com.apple.FinalCutApp | reader: final-cut-library | inside: Render Files; Transcoded Media; Analysis Files | skip: Final Cut Backups
Final Cut Pro XML | Apple | .fcpxml /fcpxmld | com.apple.FinalCut com.apple.FinalCutApp | reader: final-cut
iMovie | Apple | .imovielibrary /imovielibrary | com.apple.iMovieApp | inside: Render Files; Transcoded Media; Analysis Files
DaVinci Resolve | Blackmagic Design | .drp .drt | com.blackmagic-design.DaVinciResolve com.blackmagic-design.DaVinciResolveLite | reader: resolve | starts: 0x504b0304 | skip: CacheClip; OptimizedMedia
DaVinci Resolve project library | Blackmagic Design |  | com.blackmagic-design.DaVinciResolve com.blackmagic-design.DaVinciResolveLite | reader: resolve-library | named: Project.db
CapCut | ByteDance |  | com.lemon.lvoverseas com.lemon.lvpro | reader: capcut | named: draft_info.json; draft_content.json
Avid Media Composer | Avid | .avb |  | skip: Avid Attic; Avid MediaFiles | starts: 0x0600446f6d61696e; 0x0006446f6d61696e
Vegas Pro | Boris FX | .veg | 
Vegas Movie Studio | MAGIX | .vf | 
HitFilm | FXhome | .hfp .vegfx |  | starts: <
Camtasia | TechSmith | .cmproj .tscproj /cmproj | 
ScreenFlow | Telestream | .screenflow /screenflow | net.telestream.screenflow10 net.telestream.screenflow9
Screen Studio | Screen Studio | .screenstudio /screenstudio | com.timpler.screenstudio
Kdenlive | KDE | .kdenlive | org.kde.Kdenlive
Shotcut | Meltytech | .mlt | com.meltytech.Shotcut | starts: <
OpenShot Video Editor | OpenShot Studios | .osp | 
Olive | Olive Team | .ove | olivevideoeditor.org | starts: <?xml; OVEC
LosslessCut | Mikael Finstad | .llc | no.mifi.losslesscut-mac | starts: {
Wondershare Filmora | Wondershare | .wfp | com.wondershare.filmoramac com.wondershare.filmora-app | starts: 0x504b0304
Movavi Video Editor | Movavi | .mepj | com.movavi.videoeditorplusappstore
PowerDirector | CyberLink | .pds | com.cyberlink.powerdirectormac
VideoPad | NCH Software | .vpj | 
VSDC Video Editor | Flash-Integro | .vproj | 
EDIUS | Grass Valley | .ezp | 
Corel VideoStudio | Corel | .vsp | 
MAGIX Video Pro X | MAGIX | .mvp | 
Windows Live Movie Maker | Microsoft | .wlmp | 
Gyroflow | Gyroflow | .gyroflow | 
Aegisub | Aegisub Team | .ass |  | starts: [Script Info]; 0xefbbbf5b53637269707420496e666f5d
Wirecast | Telestream | .wcst | net.telestream.wirecast
vMix | StudioCoast | .vmix | 
mimoLive | Boinx Software | .tvshow /tvshow | 
Apple Compressor | Apple | .compressor | com.apple.Compressor com.apple.CompressorApp
Adobe After Effects | Adobe | .aep .aepx | com.adobe.AfterEffects | reader: after-effects | skip: Adobe After Effects Auto-Save; Adobe After Effects Auto-Speichern; Almacenamiento automático de Adobe After Effects; Enregistrement automatique Adobe After Effects; Salvataggio automatico Adobe After Effects; Salvamento automático do Adobe After Effects; Автосохранение Adobe After Effects; Adobe After Effects 自動保存; Adobe After Effects 자동 저장; Adobe After Effects 自动保存
Adobe Character Animator | Adobe | .chproj .puppet | 
Adobe Animate | Adobe | .fla | 
Apple Motion | Apple | .motn .moti .moef .motr | com.apple.motionapp com.apple.motionappApp | reader: motion
Fusion Studio | Blackmagic Design | .comp |  | starts: Composition {
Nuke | Foundry | .nk .nknc .nkind | 
Nuke Studio and Hiero | Foundry | .hrox | 
Natron | INRIA and the Natron community | .ntp | com.inria.Natron
Mocha Pro | Boris FX | .mocha | 
SynthEyes | Boris FX | .sni | 
Cavalry | Scene Group | .cv | com.scenegroup.cavalry | skip: autosave; Autosave | starts: {
Friction | Friction | .friction | 
Lottie Creator and dotLottie files | LottieFiles | .lottie | 
Glaxnimate | KDE | .rawr |  | starts: {
Tumult Hype | Tumult | .hype /hype | com.tumult.Hype4
Principle | Principle | .prd | com.danielhooper.principle
Spine | Esoteric Software | .spine | 
Live2D Cubism Editor | Live2D | .cmo3 .can3 | 
Toon Boom Harmony | Toon Boom Animation | .xstage | 
Toon Boom Storyboard Pro | Toon Boom Animation | .sboard .sbpz | 
Moho | Lost Marble | .moho .mohoproj .anime .anme .animeproj | 
TVPaint Animation | TVPaint Developpement | .tvpp | 
OpenToonz | OpenToonz | .tnz | io.github.opentoonz.OpenToonz
Pencil2D | Pencil2D team | .pclx .pcl | com.pencil2d.Pencil2D com.pencil.Pencil
Synfig Studio | Synfig | .sif .sifz .sfg |  | starts: <; 0x1f8b; 0x504b0304
Storyboarder | Wonder Unit | .storyboarder | com.wonderunit.storyboarder
Wick Editor | Wicklets | .wick | 
Resolume Arena and Avenue | Resolume | .avc | com.resolume.arena | starts: <
TouchDesigner | Derivative | .toe .tox | ca.derivative.TouchDesigner
Isadora | TroikaTronix | .izz | 
VDMX | VIDVOX | .vdmx5 | 
MadMapper | MadMapper | .mad | 
Millumin | Millumin | .millumin | 
Mitti | Imimot | .mitti | com.imimot.Mitti.3
Notch Builder | Notch | .dfx | 
Vuo | Kosada | .vuo | 
Quartz Composer | Apple | .qtz | 
# 3D
Blender | Blender Foundation | .blend | org.blenderfoundation.blender | reader: blender
Cinema 4D | Maxon | .c4d | net.maxon.cinema4d com.maxon.cinema4d | reader: cinema4d | skip: backup
Maya | Autodesk | .ma .mb | com.autodesk.maya com.autodesk.Maya.2024 | reader: maya | skip: incrementalSave; .mayaSwatches; autosave | starts: //Maya; FOR4; FOR8
3ds Max | Autodesk | .max |  | skip: autoback | starts: 0xd0cf11e0
Mudbox | Autodesk | .mud | 
Houdini | SideFX | .hip .hiplc .hipnc .hda .hdalc .hdanc | com.sidefx.Houdini com.sidefx.HoudiniIndie | reader: houdini | skip: backup
ZBrush | Maxon | .zpr .ztl .zbr | com.pixologic.zbrush | skip: QuickSave
Modo | Foundry | .lxo |  | starts: FORM
LightWave 3D | LightWave Digital | .lws .lwo |  | starts: LWSC; FORM
Marvelous Designer | CLO Virtual Fashion | .zprj .zpac | 
KeyShot | Luxion | .bip .ksp | 
Daz Studio | Daz 3D | .duf .daz | 
Poser | Bondware | .pz3 .pzz | 
iClone | Reallusion | .iproject | 
Character Creator | Reallusion | .ccproject | 
Cascadeur | Nekki | .casc | 
MakeHuman | MakeHuman Community | .mhm | 
VRoid Studio | pixiv | .vroid | 
Substance 3D Painter | Adobe | .spp | 
Substance 3D Designer | Adobe | .sbs |  | skip: .autosave | starts: <; 0xefbbbf
Substance 3D Stager | Adobe | .ssg | 
Material Maker | RodZilla | .ptex | com.rodzlabs.materialmaker | starts: {
ArmorPaint | Armory3D | .arm | 
Mari | Foundry | .mra | 
3DCoat | Pilgway | .3b | com.Pilgway.-DCoat
Nomad Sculpt | Hexanomad | .nom | 
Marmoset Toolbag | Marmoset | .tbscene | 
Plasticity | Nick Kallen | .plasticity | com.electron.plasticity
Cheetah3D | Martin Wengenmayer | .jas | de.wengenmayer.Cheetah3D
Wings 3D | Wings 3D | .wings | 
Dust3D | Dust3D | .ds3 | 
Metasequoia | tetraface | .mqo .mqoz | 
Blockbench | JannisX11 | .bbmodel | 
MagicaVoxel | ephtracy | .vox |  | starts: VOX
Goxel | Noctua Software | .gox | com.noctuasoftware.goxel | starts: GOX
MeshLab | ISTI-CNR | .mlp | com.vcg.meshlab | starts: <
fSpy | stuffmatic | .fspy | 
Twinmotion | Epic Games | .tm | 
D5 Render | Dimension 5 | .drs | 
Katana | Foundry | .katana | 
OctaneRender Standalone | OTOY | .ocs .orbx | 
Terragen | Planetside Software | .tgd | 
World Machine | World Machine Software | .tmd | 
Gaea | QuadSpinner | .tor .terrain | 
SpeedTree Modeler | Unity | .spm | 
OpenUSD | Alliance for OpenUSD | .usda .usdc .usd |  | starts: #usda; PXR-USDC; 0x504b0304
Reality Composer Pro | Apple | /realitycomposerpro | 
Reality Composer | Apple | .rcproject /rcproject | 
form-Z | AutoDesSys | .fmz | 
# CAD and making
SketchUp | Trimble | .skp | com.sketchup.SketchUp.2027 com.sketchup.SketchUp.2021 | starts: 0xfffeff0e
LayOut | Trimble | .layout | com.sketchup.LayOut.2027 | starts: 0x504b0304
Rhino | Robert McNeel & Associates | .3dm | com.mcneel.rhinoceros | starts: 3D Geometry File Format
Grasshopper | Robert McNeel & Associates | .gh .ghx | com.mcneel.rhinoceros
Autodesk Fusion | Autodesk | .f3d .f3z .f2d | com.autodesk.fusion360 com.autodesk.fusion | starts: 0x504b0304
AutoCAD | Autodesk | .dwg .dxf .dwt .dws | com.autodesk.AutoCAD2025 com.autodesk.AutoCADLT2023_StandAlone
QCAD | RibbonSoft | .dxf .dwg | org.qcad
LibreCAD | LibreCAD | .dxf | com.librecad.LibreCAD
MicroStation | Bentley | .dgn |  | starts: 0xd0cf11e0; 0x08097e02; 0xc80901; 0x080901
Revit | Autodesk | .rvt .rfa .rte .rft |  | skip: Revit_temp | starts: 0xd0cf11e0
Archicad | Graphisoft | .pln .pla .gsm | com.graphisoft.archicad23
Vectorworks | Vectorworks | .vwx .mcd | 
Allplan | Nemetschek | .ndw | 
Chief Architect | Chief Architect | .plan | 
Sweet Home 3D | eTeks | .sh3d | com.eteks.sweethome3d
Live Home 3D | BeLight Software | .lhzd | com.belightsoft.LiveHome3D
FreeCAD | FreeCAD | .fcstd | com.freecad.FreeCAD | starts: 0x504b0304
SolidWorks | Dassault Systemes | .sldprt .sldasm .slddrw |  | skip: simulation_results
Inventor | Autodesk | .ipt .iam .idw .ipn |  | skip: OldVersions
Solid Edge | Siemens | .par .psm .asm .dft |  | starts: 0xd0cf11e0
Siemens NX | Siemens | .prt |  | starts: SPLMSSTR; 0xd0cf11e0
Creo Parametric | PTC | .prt .asm .drw .frm |  | starts: #UGC
CATIA V5 | Dassault Systemes | .catpart .catproduct .catdrawing |  | starts: V5_CFV2
IronCAD | IronCAD | .ics |  | starts: 0xd0cf11e0
Alibre Design | Alibre | .ad_prt .ad_asm .ad_smp .ad_drw | 
SpaceClaim | Ansys | .scdoc .scdocx | 
TurboCAD | IMSI Design | .tcw | 
OpenSCAD | OpenSCAD | .scad | org.openscad.OpenSCAD
SolveSpace | SolveSpace | .slvs | com.solvespace
Zoo Design Studio | Zoo | .kcl | com.zoo.design-studio
Shapr3D | Shapr3D | .shapr | com.shapr3d.shapr | starts: 0x504b0304
LeoCAD | LeoCAD | .ldr .mpd | org.leocad.LeoCAD org.leozide.LeoCAD | starts: 0x3020
BrickLink Studio | BrickLink | .io |  | starts: 0x504b0304
KiCad | KiCad | .kicad_pro .kicad_sch .kicad_pcb .kicad_sym .kicad_mod |  | skip: .history
EAGLE | Autodesk | .sch .brd .lbr | com.autodesk.EAGLE | starts: <
Altium Designer | Altium | .prjpcb .schdoc .pcbdoc .schlib .pcblib | 
Fritzing | Fritzing | .fzz .fz | 
LightBurn | LightBurn Software | .lbrn2 .lbrn | com.LightBurnSoftware.LightBurn
Carbide Create | Carbide 3D | .c2d | com.carbide3d.Carbide
VCarve and Aspire | Vectric | .crv3d .crv | 
OpenRocket | OpenRocket | .ork | 
3MF slicers | Prusa, Bambu Lab, UltiMaker and others | .3mf | com.prusa3d.slic3r com.bambulab.bambu-studio com.softfever3d.orca-slicer com.orcaslicer.OrcaSlicer nl.ultimaker.cura.dmg nl.ultimaker.cura com.creality.crealityprint com.elegoo3d.elegoo-slicer com.qiditech.qidi-studio com.anker.pceufyMake
CHITUBOX | CBD-Tech | .chitubox | 
Lychee Slicer | Mango3D | .lys .lyt | com.mango3d.lychee
# Games
Unity | Unity Technologies | .unity .prefab .playable .vfx | com.unity3d.UnityEditor5.x com.unity3d.UnityEditor | skip: .utmp; .vs; .gradle | starts: %YAML
Unreal Engine | Epic Games | .uproject .umap .uasset |  | skip: DerivedDataCache; .vs | starts: 0xc1832a9e; {; 0xefbbbf
Godot | Godot Foundation | .godot .tscn .tres .scn .res | org.godotengine.godot | skip: .godot; .import; .mono | starts: [gd_; 0x3b20456e67696e65; config_version; RSRC; RSCC
GameMaker | YoYo Games | .yyp .yy .gml | com.yoyogames.gms2
GameMaker 8 and Studio 1 | YoYo Games | .gmk .gm81 .gm6 | 
Construct 3 | Scirra | .c3p |  | starts: 0x504b0304
Construct 2 | Scirra | .caproj | 
Defold | Defold Foundation | .collection .gui .atlas .tilemap .gui_script .particlefx | com.defold.editor | skip: .internal | named: game.project
RPG Maker VX Ace | Gotcha Gotcha Games | .rvproj2 .rvdata2 | 
Ren'Py | Ren'Py | .rpy | org.renpy.sdk
Twine | Twine | .twee .tw | 
Inky | inkle | .ink | com.inkle.inky
Tiled | Thorbjorn Lindeijer | .tmx .tsx .tmj .tsj .world .tiled-project | org.mapeditor.Tiled | starts: <; {; [
LDtk | Deepnight Games | .ldtk .ldtkl | 
TrenchBroom | TrenchBroom | .map |  | skip: autosave | starts: // Game:
Hammer Editor | Valve | .vmf | 
Adventure Game Studio | AGS | .agf .crm .ash | 
Roblox Studio | Roblox | .rbxl .rbxlx .rbxm .rbxmx |  | starts: <roblox
Cocos Creator | Cocos | .scene .fire .prefab |  | starts: [
Open 3D Engine | Open 3D Foundation | .prefab |  | starts: {
Stride | Stride | .sdpkg .sdscene .sdprefab .sdmat | 
Flax Engine | Flax | .flaxproj .scene .prefab |  | starts: {; 0xefbbbf
GB Studio | Chris Maltby | .gbsproj | 
PICO-8 | Lexaloffle | .p8 |  | starts: pico-8
TIC-80 | Nesbox | .tic | 
Scratch | Scratch Foundation | .sb3 .sb2 |  | starts: 0x504b0304
Clickteam Fusion | Clickteam | .mfa | 
SceneKit Editor (Xcode) | Apple | .scn .sks | com.apple.dt.Xcode | starts: bplist00; <?xml
# Images and illustration
Adobe Photoshop | Adobe | .psd .psb | com.adobe.Photoshop | reader: photoshop
Adobe Illustrator | Adobe | .ai .ait | com.adobe.illustrator | reader: illustrator
Affinity | Canva | .af .afphoto .afdesign .afpub .aftemplate | com.canva.affinity com.seriflabs.affinityphoto2 com.seriflabs.affinityphoto com.seriflabs.affinitydesigner2 com.seriflabs.affinitydesigner com.seriflabs.affinitypublisher2 com.seriflabs.affinitypublisher | reader: affinity | starts: 0x00ff4b41
GIMP | The GIMP Team | .xcf | org.gimp.gimp-2.10 org.gimp.gimp-3.0 org.gimp.gimp org.gimp.gimp-3.2 | reader: gimp
Krita | Krita Foundation | .kra .krz | org.kde.krita org.krita.krita org.krita | reader: krita
Procreate | Savage Interactive | .procreate |  | reader: procreate
Clip Studio Paint | Celsys | .clip | jp.co.celsys.CLIPSTUDIOPAINT | reader: clipstudio | starts: CSFCHUNK
Pixelmator Pro | Apple | .pxd /pxd | com.pixelmatorteam.pixelmator.x com.apple.pixelmator | reader: pixelmator
Pixelmator Classic | Pixelmator Team | .pxm | 
Paint.NET | dotPDN | .pdn | 
PaintTool SAI | SYSTEMAX | .sai .sai2 | 
Aseprite | Igara Studio | .aseprite .ase | org.aseprite.Aseprite | reader: aseprite
Acorn | Flying Meat | .acorn | com.flyingmeat.Acorn8
PaintShop Pro | Alludo | .pspimage .psp | 
Corel PHOTO-PAINT | Alludo | .cpt |  | starts: CPT
Corel Painter | Alludo | .rif | 
ArtRage | Ambient Design | .ptg | com.ambientdesign.artragevitae
Rebelle | Escape Motions | .reb | 
MediBang Paint | MediBang | .mdp | com.medibang.cloudalpaca
MyPaint, Pinta and Drawpile | OpenRaster | .ora |  | reader: picture
LazPaint | LazPaint | .lzp .ora | com.company.lazpaint
Pixelorama | Orama Interactive | .pxo | com.orama-interactive.pixelorama
Piskel | Piskel | .piskel | 
PhotoLine | Computerinsel | .pld | 
PhotoScape X | Mooii Tech | .psxprj | org.photoscape.PhotoScapeX
PureRef | Idyllic Pixel | .pur | pureref.app-id
Inkscape | Inkscape Project | .svg .svgz | org.inkscape.Inkscape
CorelDRAW | Alludo | .cdr |  | starts: PK; RIFF
Linearity Curve | Linearity | .curve .vectornator | com.linearity.vn
Amadine | BeLight Software | .amadine | com.belightsoft.Amadine
Xara Designer | Xara | .xar |  | starts: XARA
# Design and layout
Adobe InDesign | Adobe | .indd .idml .indt .indb .indl | com.adobe.InDesign | reader: indesign
Figma | Figma | .fig .jam .deck | com.figma.Desktop com.figma.DesktopBeta | reader: figma | starts: PK; fig-
Sketch | Sketch B.V. | .sketch | com.bohemiancoding.sketch3 com.bohemiancoding.sketch3.beta | reader: sketch
Adobe XD | Adobe | .xd | com.adobe.xd | reader: xd
Lunacy | Icons8 | .free | com.icons8.Lunacy
ProtoPie | Studio XID | .pie | io.protopie
Axure RP | Axure | .rp .rplib | com.axure.AxureRP11
Balsamiq Wireframes | Balsamiq Studios | .bmpr | com.balsamiq.wireframes
OmniGraffle | The Omni Group | .graffle .gtemplate /graffle | com.omnigroup.OmniGraffle7 com.omnigroup.OmniGraffle7.MacAppStore
draw.io | JGraph | .drawio .dio | com.jgraph.drawio.desktop
Microsoft Visio | Microsoft | .vsdx .vsdm .vsd | 
EdrawMax | Wondershare | .eddx | com.edrawsoft.edrawmax
XMind | XMind | .xmind | net.xmind.vana.app org.xmind.cathy.application
MindNode | IdeasOnCanvas | .mindnode /mindnode | com.ideasoncanvas.mindnode
MindManager | Alludo | .mmap | com.mindjet.mindmanager.26
EdrawMind | Wondershare | .emmx | com.edrawsoft.mindmaster
Freeplane | Freeplane | .mm | org.freeplane.launcher | starts: <map
Excalidraw | Excalidraw | .excalidraw | com.chocoford.excalidraw
tldraw | tldraw | .tldr | com.tldraw.desktop
Monodraw | Helftone | .monopic | com.helftone.monodraw
Silhouette Studio | Silhouette America | .studio3 | 
Glyphs | Glyphs GmbH | .glyphs .glyphspackage /glyphspackage | com.GeorgSeifert.Glyphs4
FontLab | Fontlab Ltd. | .vfj .vfc .vfb | com.fontlab.fontlab8
RoboFont | TypeMyType | .ufoz .designspace /ufo | com.typemytype.robofont4
FontForge | FontForge | .sfd .sfdir /sfdir |  | starts: SplineFontDB
BirdFont | BirdFont | .birdfont | org.birdfont.birdfont
Hugin | Hugin | .pto |  | starts: # hugin
PTGui | New House Internet Services | .pts |  | starts: {
Adobe InCopy | Adobe | .icml .incx | 
QuarkXPress | Quark | .qxp .qxd .qpt .qxt | 
Scribus | Scribus Team | .sla | net.scribus | starts: <
Adobe FrameMaker | Adobe | .fm .book |  | starts: <MakerFile; <Book
Microsoft Publisher | Microsoft | .pub |  | starts: 0xd0cf11e0
Swift Publisher | BeLight Software | .spub | com.belightsoft.SwiftPublisher5
LyX | The LyX Team | .lyx | org.lyx.lyx
Vellum | 180g | .vellum /vellum | co.180g.Vellum
# Writing and office
Microsoft PowerPoint | Microsoft | .pptx .pptm .ppt .potx | com.microsoft.Powerpoint
Keynote | Apple | .key /key | com.apple.Keynote com.apple.iWork.Keynote | starts: 0x504b0304
iA Presenter | iA | .iapresenter /iapresenter | net.ia.presenter
Microsoft Word | Microsoft | .docx .docm .doc .dotx | com.microsoft.Word
Microsoft Excel | Microsoft | .xlsx .xlsm .xlsb .xls | com.microsoft.Excel
Pages | Apple | .pages /pages | com.apple.Pages com.apple.iWork.Pages
Numbers | Apple | .numbers /numbers | com.apple.Numbers com.apple.iWork.Numbers
LibreOffice | The Document Foundation | .odt .ods .odp .odg .fodt .fods .fodp .fodg | org.libreoffice.script
WPS Office | Kingsoft | .wps .et .dps | com.kingsoft.wpsoffice.mac.global | starts: 0xd0cf11e0
Scrivener | Literature & Latte | .scriv /scriv | com.literatureandlatte.scrivener3 | inside: QuickLook
Final Draft | Cast & Crew | .fdx .fdxt | com.finaldraft.finaldraftappstore.v13
Fade In | GCC Productions | .fadein | com.generalcoffee.fadein
Celtx (desktop) | Celtx | .celtx | 
Highland Pro | Quote-Unquote Apps | .highland .fountain | com.quoteunquoteapps.highland.pro
Movie Magic Screenwriter | Write Brothers | .mmsw | 
Story Architect | Story Apps | .starc | 
Manuskript | Olivier Keshavjee | .msk | ch.theologeek.manuskript
novelWriter | Veronica Berglyd Olsen | .nwx .nwd | 
yWriter | Spacejock Software | .yw7 | 
Plottr | Fictional Devices | .pltr | 
Obsidian | Obsidian | .canvas | md.obsidian | skip: .trash | starts: {
Mellel | RedleX | .mellel /mellel | com.redlex.mellel6
Tinderbox | Eastgate Systems | .tbx | com.eastgate.Tinderbox-12
Scapple | Literature & Latte | .scap | com.literatureandlatte.scapple
OmniOutliner | The Omni Group | .ooutline /ooutline | com.omnigroup.OmniOutliner6
Curio | Zengobi | .curio /curio | com.zengobi.curio
"""
