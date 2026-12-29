{-# LANGUAGE DeriveAnyClass #-}
{-# LANGUAGE DeriveGeneric #-}
{-# LANGUAGE DerivingStrategies #-}
{-# LANGUAGE DisambiguateRecordFields #-}
{-# LANGUAGE OverloadedStrings #-}
{-# LANGUAGE StaticPointers #-}
{-# OPTIONS_GHC -Wall #-}

-- Copyright 2026 Google Inc. All Rights Reserved.
--
-- Use of this source code is governed by a BSD-style
-- license that can be found in the LICENSE file or at
-- https://developers.google.com/open-source/licenses/bsd

-- | Helpers to generate Haskell files from @.proto@ files, as part of a
-- @SetupHooks.hs@ script (that is, for packages with @build-type: Hooks@).
--
-- These functions assume that the @proto-lens-protoc@ and @protoc@
-- executables are on the @PATH@, and throw an exception otherwise.  The
-- @proto-lens-protoc@ executable is installed automatically as part of
-- installing this package; in particular, it should be enough to list
-- @proto-lens-protoc@ in the @build-tool-depends@ of the user package.
--
-- For example, in @foo-bar-proto.cabal@:
--
-- @
-- cabal-version: 3.14
-- name: foo-bar-proto
-- build-type: Hooks
-- extra-source-files: src/foo/bar.proto
--
-- custom-setup
--   setup-depends: base
--                , Cabal-hooks
--                , proto-lens-setup-hooks
--
-- library
--     exposed-modules: Proto.Foo.Bar
--                      Proto.Foo.Bar_Fields
--     autogen-modules: Proto.Foo.Bar
--                      Proto.Foo.Bar_Fields
--     build-tool-depends: proto-lens-protoc:proto-lens-protoc
--     build-depends: base
--                  , proto-lens-runtime
--                  , ...
-- @
--
-- Next, write a @SetupHooks.hs@ file that uses "Data.ProtoLens.SetupHooks" and
-- specifies the directory containing the @.proto@ files.  For example:
--
-- @
-- module SetupHooks where
--
-- import Data.ProtoLens.SetupHooks
--
-- setupHooks :: SetupHooks
-- setupHooks = protoLensSetupHooks "src"
-- @
--
-- Then, when you invoke @cabal@, Cabal will generate Haskell files from
-- the .proto files, and use them as part of building the library, executable,
-- etc.
--
-- Note that the generated modules /must/ be listed in @autogen-modules@:
-- Cabal does not run the code generation for modules which are only listed
-- in @exposed-modules@ or @other-modules@.
module Data.ProtoLens.SetupHooks
  ( protoLensSetupHooks,
    protoLensSetupHooksWith,

    -- * Re-exports
    SetupHooks,
    LocalBuildInfo,
  )
where

import Control.Monad (filterM, forM_, unless, when)
import Control.Monad.IO.Class (liftIO)
import qualified Data.ByteString as BS
import Data.Functor ((<&>))
import Data.List (nub)
import qualified Data.List.NonEmpty as NonEmpty
import Data.ProtoLens.Compiler.ModuleName (protoModuleName)
import Distribution.Compat.Prelude (Binary, fromString)
import qualified Distribution.InstalledPackageInfo as InstalledPackageInfo
import qualified Distribution.ModuleName as ModuleName
import Distribution.PackageDescription (PackageDescription (extraSrcFiles, specVersion))
import Distribution.Simple.Build.Inputs (LocalBuildInfo (..), TargetInfo (targetCLBI, targetComponent))
import Distribution.Simple.Glob (matchDirFileGlob)
import Distribution.Simple.InstallDirs (datadir)
import Distribution.Simple.LocalBuildInfo (absoluteInstallDirs, componentPackageDeps, mbWorkDirLBI)
import qualified Distribution.Simple.PackageIndex as PackageIndex
import Distribution.Simple.Setup (copyDest, copyVerbosity, fromFlag)
import Distribution.Simple.SetupHooks
  ( BuildHooks (preBuildComponentRules),
    BuildInfo (autogenModules),
    Component (..),
    Dependency (FileDependency),
    Dict (Dict),
    InstallHooks (installComponentHook),
    Location (..),
    PreBuildComponentInputs (..),
    RulesM,
    SetupHooks (buildHooks, installHooks),
    autogenComponentModulesDir,
    mkCommand,
    noBuildHooks,
    noInstallHooks,
    noSetupHooks,
    registerRule_,
    rules,
    staticRule,
  )
import qualified Distribution.Simple.SetupHooks as Hooks (InstallComponentInputs (..))
import Distribution.Simple.Utils (createDirectoryIfMissingVerbose, installOrdinaryFile)
import Distribution.Types.Component (componentBuildInfo)
import Distribution.Utils.Path (getSymbolicPath, interpretSymbolicPath, makeRelativePathEx, makeSymbolicPath)
import Distribution.Verbosity (normal)
import GHC.Generics (Generic)
import System.Directory
  ( copyFile,
    createDirectoryIfMissing,
    doesDirectoryExist,
    doesFileExist,
    findExecutable,
  )
import System.FilePath
  ( equalFilePath,
    isRelative,
    makeRelative,
    takeDirectory,
    takeExtension,
    (<.>),
    (</>),
  )
import System.IO (hPutStrLn, stderr)
import System.IO.Temp (withSystemTempDirectory)
import System.Process (callProcess)

-- | Cabal 'SetupHooks' that auto-generates Haskell files from .proto files which are:
--
-- * Listed in the @.cabal@ file under @extra-source-files@,
--
-- * Located under the given root directory, and
--
-- * Correspond to a module (@"Proto.*"@) in the @autogen-modules@ of some
--   component in the @.cabal@ file.  (For a file @foo\/bar.proto@, those are
--   @Proto.Foo.Bar@ and @Proto.Foo.Bar_Fields@.)
--
-- The generated files are written to the autogen directory of each component
-- that needs them. The .proto files are also installed, so that other
-- packages can import them.
--
-- Throws an exception if the @proto-lens-protoc@ or @protoc@ executables are
-- not on the PATH.
--
-- See 'protoLensSetupHooksWith' if you need to customize the way
-- .proto files are found.
protoLensSetupHooks ::
  -- | The root directory under which .proto files can be found.
  FilePath ->
  SetupHooks
protoLensSetupHooks root = protoLensSetupHooksWith root (packageProtos root)

-- | Like 'protoLensSetupHooks', but the .proto files to process are given by
-- a function instead of being taken from @extra-source-files@.
protoLensSetupHooksWith ::
  -- | The root directory under which .proto files can be found.
  FilePath ->
  -- | A function to return a list of .proto files. Takes the Cabal package
  -- description as input. Non-absolute paths are treated as relative to the
  -- provided root directory.
  (LocalBuildInfo -> IO [FilePath]) ->
  SetupHooks
protoLensSetupHooksWith root getProtos =
  noSetupHooks
    { buildHooks =
        noBuildHooks
          { preBuildComponentRules = Just $ rules (static ()) (protoRules root getProtos)
          },
      installHooks =
        noInstallHooks
          { installComponentHook = Just (installProtos root getProtos)
          }
    }

packageProtos :: FilePath -> LocalBuildInfo -> IO [FilePath]
packageProtos root lbi = do
  let pkg = localPkgDescr lbi
  concat
    <$> mapM
      (fmap (map getSymbolicPath) . matchDirFileGlob normal (specVersion pkg) (mbWorkDirLBI lbi))
      (extraSrcFiles pkg)
    <&> filter (\f -> takeExtension f == ".proto")
      . map (makeRelative root)
      . filter isSubdirectory
  where
    isSubdirectory f =
      isRelative f
        && equalFilePath f (root </> makeRelative root f)

-- | Generate the modules of a single component.
--
-- Only the modules which are both generated from one of the .proto files and
-- listed in the @autogen-modules@ of the component are ultimately generated.
protoRules ::
  FilePath ->
  (LocalBuildInfo -> IO [FilePath]) ->
  PreBuildComponentInputs ->
  RulesM ()
protoRules root getProtos inputs = do
  protoFiles <- liftIO $ getProtos lbi
  let needed =
        [ (f, ms)
        | f <- protoFiles,
          -- This filter ensures that a hand-written 'Proto.*' module is left alone.
          -- The requirement remains that an autogenerated module should be listed,
          -- as with proto-lens-setup
          let ms = filter (`elem` componentAutogen) (protoGeneratedModules f),
          not (null ms)
        ]
  case NonEmpty.nonEmpty (concatMap snd needed) of
    Nothing -> pure ()
    Just outputs -> do
      importDirs <- liftIO dependencyImportDirs
      registerRule_ ("protoc-" <> fromString root) $
        staticRule
          ( mkCommand
              (static Dict)
              (static runProtoc)
              ProtocArgs
                { protoRoot = resolve (makeSymbolicPath root),
                  protoImportDirs = importDirs,
                  protoInputs = map fst needed,
                  outputDir = resolve (autogenComponentModulesDir lbi clbi),
                  outputFiles = nub [ModuleName.toFilePath m <.> "hs" | m <- NonEmpty.toList outputs]
                }
          )
          [ FileDependency
              ( Location
                  { locationBaseDir = makeSymbolicPath root,
                    locationRelPath = makeRelativePathEx f
                  }
              )
          | (f, _) <- needed
          ]
          ( fmap
              ( \m ->
                  Location
                    { locationBaseDir = autogenComponentModulesDir lbi clbi,
                      locationRelPath = makeRelativePathEx (ModuleName.toFilePath m <.> "hs")
                    }
              )
              outputs
          )
  where
    lbi = localBuildInfo inputs
    target = targetInfo inputs
    clbi = targetCLBI target
    componentAutogen = autogenModules (componentBuildInfo (targetComponent target))
    -- Package-relative paths must be resolved with respect to the package
    -- directory. As per Cabal hooks guidelines, this may not be the current
    -- working directory!
    resolve = interpretSymbolicPath (mbWorkDirLBI lbi)

    dependencyImportDirs =
      filterM doesDirectoryExist $
        [ InstalledPackageInfo.dataDir info </> protoLensImportsPrefix
        | (unitId, _) <- componentPackageDeps clbi,
          Just info <- [PackageIndex.lookupUnitId (installedPkgs lbi) unitId]
        ]

    protoGeneratedModules f =
      [ ModuleName.fromString m
      | m <- [protoModuleName f, protoModuleName f ++ "_Fields"]
      ]

protoLensImportsPrefix :: FilePath
protoLensImportsPrefix = "proto-lens-imports"

data ProtocArgs = ProtocArgs
  { protoRoot :: FilePath,
    protoImportDirs :: [FilePath],
    -- | Relative to 'protoRoot'.
    protoInputs :: [FilePath],
    outputDir :: FilePath,
    -- | Relative to 'outputDir'.
    outputFiles :: [FilePath]
  }
  deriving stock (Show, Generic)
  deriving anyclass (Binary)

-- | Run the proto compiler into a temporary directory, then copy the files
-- needed by the component over to its autogen directory.
--
-- In order to not trigger GHC's recompilation checking unnecessarily, we don't
-- copy files if they have not changed, which would update their metadata and
-- potentially trigger rebuilds
runProtoc :: ProtocArgs -> IO ()
runProtoc args = withSystemTempDirectory "protoc-out" $ \tmpDir -> do
  generateProtos (protoRoot args : protoImportDirs args) tmpDir (map (protoRoot args </>) (protoInputs args))
  forM_ (outputFiles args) $ \f -> do
    let sourcePath = tmpDir </> f
    sourceExists <- doesFileExist sourcePath
    when sourceExists $
      copyIfDifferent sourcePath (outputDir args </> f)
  where
    copyIfDifferent sourcePath targetPath = do
      targetExists <- doesFileExist targetPath
      identical <-
        if not targetExists
          then pure False
          else do
            sourceContents <- BS.readFile sourcePath
            targetContents <- BS.readFile targetPath
            pure (sourceContents == targetContents)
      unless identical $ do
        createDirectoryIfMissing True (takeDirectory targetPath)
        copyFile sourcePath targetPath

    generateProtos :: [FilePath] -> FilePath -> [FilePath] -> IO ()
    generateProtos _ _ [] = pure ()
    generateProtos imports output files = do
      protoLensProtoc <-
        findExecutableOrDie
          "proto-lens-protoc"
          "Please file a bug at https://github.com/google/proto-lens/issues ."
      protoc <-
        findExecutableOrDie "protoc" $
          "Follow the installation instructions at "
            ++ "https://google.github.io/proto-lens/installing-protoc.html ."
      createDirectoryIfMissing True output
      callProcess protoc $
        [ "--plugin=protoc-gen-haskell=" ++ protoLensProtoc,
          "--haskell_out=" ++ output
        ]
          ++ ["--proto_path=" ++ p | p <- imports]
          ++ files

    findExecutableOrDie :: String -> String -> IO FilePath
    findExecutableOrDie name debugMsg = do
      maybePath <- findExecutable name
      case maybePath of
        Just path -> pure path
        Nothing -> do
          let sep = "=========="
          hPutStrLn stderr sep
          hPutStrLn stderr $
            "Error: couldn't find the executable "
              ++ show name
              ++ " in your $PATH."
              ++ "\n    "
              ++ debugMsg
          hPutStrLn stderr sep
          error $ "Missing executable " ++ show name

installProtos :: FilePath -> (LocalBuildInfo -> IO [FilePath]) -> Hooks.InstallComponentInputs -> IO ()
installProtos root getProtos Hooks.InstallComponentInputs {Hooks.copyFlags = flags, Hooks.localBuildInfo = lbi, Hooks.targetInfo = target} =
  case targetComponent target of
    CLib _ -> do
      let destDir = datadir (absoluteInstallDirs (localPkgDescr lbi) lbi (fromFlag (copyDest flags))) </> protoLensImportsPrefix
          srcRoot = interpretSymbolicPath (mbWorkDirLBI lbi) (makeSymbolicPath root)
      protoFiles <- getProtos lbi
      copyProtosToDataDir (fromFlag (copyVerbosity flags)) srcRoot destDir protoFiles
    _ -> pure ()
  where
    copyProtosToDataDir verb srcRoot destDir files = do
      forM_ files $ \f -> do
        let destFile = destDir </> f
        createDirectoryIfMissingVerbose verb True (takeDirectory destFile)
        installOrdinaryFile verb (srcRoot </> f) destFile
