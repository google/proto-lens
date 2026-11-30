-- Copyright 2026 Google LLC. All Rights Reserved.
--
-- Use of this source code is governed by a BSD-style
-- license that can be found in the LICENSE file or at
-- https://developers.google.com/open-source/licenses/bsd

-- | Tests the code generated for the Protobuf Editions feature
-- @message_encoding@.  The expected wire format matches the C++
-- implementation.
{-# LANGUAGE OverloadedStrings #-}
module Main (main) where

import Data.List (isInfixOf)
import qualified Data.Map as Map
import Data.Proxy (Proxy(..))
import qualified Data.Text.Lazy as LT
import Data.ByteString.Builder (Builder)
import Data.Int (Int32)
import Data.Word (Word64)
import Data.ProtoLens
    ( decodeMessage
    , defMessage
    , encodeMessage
    , readMessageWithRegistry
    , register
    , showMessageWithRegistry
    )
import qualified Data.ProtoLens.Any as Any
import Lens.Family2 ((&), (.~), (^.))
import Test.Tasty (testGroup)
import Test.Tasty.HUnit (assertBool, assertFailure, testCase, (@?=))

import Proto.MessageEncoding (Encodings, Encodings'Group, Encodings'GroupLike, Inner)
import qualified Proto.MessageEncoding_Fields as F
import qualified Proto.MessageEncodingDep_Fields as D

import Data.ProtoLens.TestUtil

defEncodings :: Encodings
defEncodings = defMessage

inner :: Int32 -> Inner
inner x = defMessage & F.a .~ x

groupLike :: Int32 -> Encodings'GroupLike
groupLike x = defMessage & F.c .~ x

-- | Fields encoded in the tag-delimited format, with the given field number.
delimitedField :: Word64 -> Builder -> Builder
delimitedField n x = tagged n GroupStart <> x <> tagged n GroupEnd

-- | An int32 field with the given field number and value.
intField :: Word64 -> Int32 -> Builder
intField n x = tagged n $ VarInt $ fromIntegral x

-- | Nested unknown groups with field number 5.
nestedUnknownGroups :: Int -> Builder
nestedUnknownGroups n =
    mconcat (replicate n $ tagged 5 GroupStart)
        <> mconcat (replicate n $ tagged 5 GroupEnd)

main :: IO ()
main = testMain
  [ testGroup "message_encoding"
    [ serializeTo "inherited DELIMITED"
        (defEncodings & F.delimited .~ inner 150)
        (braced "delimited" $ keyedInt "a" 150)
        (delimitedField 1 $ intField 1 150)

    , serializeTo "field-level LENGTH_PREFIXED override"
        (defEncodings & F.lengthPrefixed .~ inner 150)
        (braced "length_prefixed" $ keyedInt "a" 150)
        (tagged 2 $ Lengthy $ intField 1 150)

    , serializeTo "repeated DELIMITED"
        (defEncodings & F.repeatedDelimited .~ [inner 1, inner 2])
        (braced "repeated_delimited" (keyedInt "a" 1)
            $+$ braced "repeated_delimited" (keyedInt "a" 2))
        (delimitedField 3 (intField 1 1) <> delimitedField 3 (intField 1 2))

    , serializeTo "oneof DELIMITED"
        (defEncodings & F.oneofDelimited .~ inner 1)
        (braced "oneof_delimited" $ keyedInt "a" 1)
        (delimitedField 4 $ intField 1 1)

    , serializeTo "map fields stay LENGTH_PREFIXED"
        (defEncodings & F.innerMap .~ Map.singleton 1 (inner 2))
        (braced "inner_map" $ keyedInt "key" 1 $+$ braced "value" (keyedInt "a" 2))
        (tagged 6 $ Lengthy $ intField 1 1 <> tagged 2 (Lengthy $ intField 1 2))

    , serializeTo "DELIMITED type from another file"
        (defEncodings & F.otherFile .~ (defMessage & D.foo .~ 3))
        (braced "other_file" $ keyedInt "foo" 3)
        (delimitedField 7 $ intField 1 3)
    ]

  , testGroup "group-like fields"
    [ serializeTo "group-like field"
        (defEncodings & F.group .~ (defMessage & F.b .~ 4))
        (braced "Group" $ keyedInt "b" 4)
        (delimitedField 8 $ intField 1 4)

    , serializeTo "shared group-like type"
        (defEncodings & F.grouplike .~ groupLike 1)
        (braced "GroupLike" $ keyedInt "c" 1)
        (delimitedField 9 $ intField 1 1)

    , serializeTo "shared type in another DELIMITED field"
        (defEncodings & F.notgrouplike .~ groupLike 2)
        (braced "notgrouplike" $ keyedInt "c" 2)
        (delimitedField 10 $ intField 1 2)

    , serializeTo "shared type in a LENGTH_PREFIXED field"
        (defEncodings & F.grouplikeLengthPrefixed .~ groupLike 3)
        (braced "grouplike_length_prefixed" $ keyedInt "c" 3)
        (tagged 11 $ Lengthy $ intField 1 3)

    , serializeTo "shared type in a map field"
        (defEncodings & F.grouplikeMap .~ Map.singleton 1 (groupLike 4))
        (braced "grouplike_map" $ keyedInt "key" 1 $+$ braced "value" (keyedInt "c" 4))
        (tagged 12 $ Lengthy $ intField 1 1 <> tagged 2 (Lengthy $ intField 1 4))
    ]

  -- The END_GROUP tag belongs to the field, so the message types of
  -- DELIMITED fields encode normally on their own.
  , testGroup "standalone types"
    [ serializeTo "shared type" (inner 150) (keyedInt "a" 150) (intField 1 150)
    , serializeTo "group-like type"
        (defMessage & F.b .~ 4 :: Encodings'Group)
        (keyedInt "b" 4)
        (intField 1 4)
    , testCase "empty group-like type" $
        encodeMessage (defMessage :: Encodings'Group) @?= ""
    ]

  , testGroup "parsing"
    [ testCase "preserves nested unknown groups" $ do
        let bytes = toStrictByteString $ delimitedField 1 $
                        intField 1 1
                        <> delimitedField 5 (intField 2 7)
        case decodeMessage bytes :: Either String Encodings of
            Left e -> assertFailure e
            Right m -> do
                m ^. F.delimited . F.a @?= 1
                encodeMessage m @?= bytes

    , testCase "allows nested unknown groups up to recursion limit" $
        case decodeMessage (toStrictByteString $ delimitedField 1 $
                                intField 1 1 <> nestedUnknownGroups 99)
                :: Either String Encodings of
            Left e -> assertFailure e
            Right m -> m ^. F.delimited . F.a @?= 1

    , deserializeFrom "rejects nested unknown groups exceeding recursion limit"
        (Nothing :: Maybe Encodings)
        (delimitedField 1 $ nestedUnknownGroups 100)

    , deserializeFrom "rejects mismatched end-group tag"
        (Nothing :: Maybe Encodings)
        (tagged 1 GroupStart <> intField 1 1 <> tagged 2 GroupEnd)

    , deserializeFrom "rejects missing end-group tag"
        (Nothing :: Maybe Encodings)
        (tagged 1 GroupStart <> intField 1 1)
    ]

  , testCase "DELIMITED google.protobuf.Any in text format" $ do
        let registry = register (Proxy :: Proxy Inner)
            m = defEncodings & F.any .~ Any.pack (inner 5)
            s = showMessageWithRegistry registry m
        assertBool s $ "[type.googleapis.com/message_encoding.Inner]" `isInfixOf` s
        readMessageWithRegistry registry (LT.pack s) @?= Right m

  , runTypedTest (roundTripTest "roundtrip Encodings" :: TypedTest Encodings)
  ]
